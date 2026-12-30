require 'minitest/autorun'
require_relative '../lib/citri/prompt_cache'

class PromptCacheTest < Minitest::Test
  # The smallest engine: bind keeps one target; prefill writes its rows.
  class Cache < Citri::PromptCache
    def initialize(target, capacity = 1 << 20, **options)
      super(capacity, **options)
      @fake = target
    end

    private

    def bind(*) = @target ||= @fake

    def prefill_segment(ids, pos, stop, timings)
      @target.prefill(ids.slice(pos, stop-pos)) { |_, n| timings&.advance_prompt(n) }
    end
  end

  # Position-indexed attention rows and recurrent state, which can rewind
  # only to a saved boundary. Snapshots hold the position and the token sum.
  class Target
    attr_reader :tokens
    def initialize
      @tokens, @rows = [], []
    end
    def position = @tokens.size
    def state_bytes = 16
    def kv_bytes(n) = n*8
    def snapshot = [[[position,@tokens.sum].pack('Q2')],@tokens.last]

    def prefill(ids)
      pos = position
      @rows[pos,ids.size] = ids
      @tokens.concat(ids)
      yield pos,ids.size
    end

    def rewind(n,saved)
      @tokens.slice!(n..)
      raise 'wrong KV' unless @tokens == @rows.first(n)
      raise 'wrong checkpoint' unless n.zero? || saved == snapshot
    end

    def transfer_kv(n,kv,stored_tokens=nil)
      if kv.is_a?(Array)
        stored_tokens ? @rows = kv.first(n) : kv.concat(@rows.first(n))
      elsif stored_tokens
        raise 'unexpected named file' if File.exist?(kv.path)
        raise 'wrong size' unless kv.size == kv_bytes(stored_tokens)
        @rows = kv.pread(kv_bytes(n),0).unpack('Q*')
      else
        kv.pwrite(@rows.first(n).pack('Q*'),0)
      end
    end
  end

  def cache(target = Target.new, storage: :file, **options) = Cache.new(target, storage: storage, **options)

  def warm(c,key,ids,reuse:true)
    c.generate(ids,0,sampling:nil,seed:1,reuse:reuse,key:key)
    c.cached_tokens
  end

  def each_storage
    [:file,:ram].each do |storage|
      c = yield storage
    ensure
      c&.close
    end
  end

  def test_live_session_rewinds_and_extends_without_spilling_kv
    target = Target.new
    def target.transfer_kv(*) = raise('unexpected KV transfer')
    c = cache(target)
    assert_equal 0,warm(c,'a',[1,2,3])
    target.prefill([3,4,5]) {} # Simulate decoding past the prompt checkpoint.
    assert_equal 2,warm(c,'a',[1,2,3,4,6,7])
    assert_equal 5,warm(c,'a',[1,2,3,4,6,7,8])
  ensure
    c&.close
  end

  def test_four_sessions_restore_exact_rows_and_evict_the_least_recently_used
    each_storage do |storage|
      c = cache(storage: storage)
      %w[A B C D].each { |k| assert_equal 0,warm(c,k,[1,k.ord,3]) }
      assert_equal 2,warm(c,'A',[1,'A'.ord,9])
      assert_equal 0,warm(c,'E',[1,'E'.ord,3])
      assert_equal 2,warm(c,'C',[1,'C'.ord,3])
      assert_equal 0,warm(c,'B',[1,'B'.ord,3])
      c
    end
  end

  def test_session_eviction_and_close
    c = cache(sessions:3)
    %w[a b c].each { |k| assert_equal 0,warm(c,k,[1,k.ord,3]) }
    parked = c.instance_variable_get(:@parked)
    a,b = parked.map(&:kv)
    assert_equal 2,warm(c,'a',[1,97,4])
    assert a.closed?
    refute b.closed?
    assert_equal 0,warm(c,'d',[5,6,7])
    assert b.closed?
    assert_equal 0,warm(c,'b',[1,98,3])
    files = parked.map(&:kv)
    c.close
    assert files.all?(&:closed?)
  end

  def test_branch_uses_valid_checkpoint_and_discards_abandoned_suffix
    each_storage do |storage|
      c = cache(storage: storage)
      ids = (0...17000).to_a
      assert_equal 0,warm(c,nil,ids)
      edit = ids.dup
      edit[12000] = -1
      assert_equal 8192,warm(c,nil,edit)
      assert_equal edit.size-1,warm(c,nil,edit)
      assert_equal 0,warm(c,nil,edit,reuse:false)
      c
    end
  end

  def test_shared_checkpoint_survives_unkeyed_branch
    each_storage do |storage|
      c = cache(storage: storage, sessions:2)
      a = Array.new(20000,1)
      b = Array.new(20000,2)
      b[0,9000] = a.first(9000)
      assert_equal 0,warm(c,nil,a)
      assert_equal 8192,warm(c,nil,b)
      assert_equal 19999,warm(c,nil,a)
      assert_equal 19999,warm(c,nil,b)
      assert_equal 8192,warm(c,nil,a.first(10000))
      c
    end
  end

  def test_partial_resume_keeps_parked_tail_for_full_return
    each_storage do |storage|
      c = cache(storage: storage, sessions: 4)
      a = Array.new(20000,1)
      b = Array.new(20000,2)
      assert_equal 0,warm(c,nil,a)
      assert_equal 0,warm(c,nil,b)
      # Shorter branch sharing a prefix partially resumes parked a...
      assert_equal 8192,warm(c,nil,a.first(10000))
      assert_equal 19999,warm(c,nil,b)
      # ...and the full a history must still hit, not re-prefill.
      assert_equal 19999,warm(c,nil,a)
      c
    end
  end

  def test_zero_host_budget_retains_only_live_state
    each_storage do |storage|
      c = cache(storage: storage, ram_mib:0)
      assert_equal 0,warm(c,'A',[1,2,3])
      assert_equal 2,warm(c,'A',[1,2,3,4])
      assert_equal 0,warm(c,'B',[1,2,3])
      assert_equal 0,warm(c,'A',[1,2,3])
      c
    end
  end

  def test_parked_kv_counts_toward_budget
    c = cache(ram_mib:1)
    ids = Array.new(40000,1)
    %w[a b c].each { |k| assert_equal 0,warm(c,k,ids) }
    assert_equal ['b'],c.instance_variable_get(:@parked).map(&:key)
    assert_equal 39999,warm(c,'b',ids)
    assert_equal 0,warm(c,'a',ids)
  ensure
    c&.close
  end

  def test_automatic_restore_of_a_parked_unkeyed_sequence
    each_storage do |storage|
      c = cache(storage: storage)
      assert_equal 0,warm(c,nil,[1,2,3,4])
      assert_equal 0,warm(c,nil,[5,6,7,8])
      assert_equal 3,warm(c,nil,[1,2,3,9])
      c
    end
  end

  def test_file_is_unlinked_and_slots_are_reused
    spill = Citri::SpillFile.new(8)
    assert_empty Dir.glob(File.join(Dir.tmpdir, "citri-#{Process.pid}-*"))
    a = spill.store(['abc','defgh'])
    b = spill.store(['12345678'])
    assert_equal ['abc','defgh'], spill.load(a,[3,5])
    assert_equal ['12345678'], spill.load(b,[8])
    spill.release(a)
    assert_equal a, spill.store(['zzzzzzzz'])
    assert_equal ['zzzzzzzz'], spill.load(a,[8])
  ensure
    spill&.close
  end

  def test_target_and_draft_share_one_checkpoint_slot
    target = Struct.new(:state_bytes,:snapshot).new(8,[['abcd','efgh'],[9,8,7]])
    draft = Struct.new(:state_bytes,:snapshot).new(6,[['ij','klmn'],[7,19]])
    c = Cache.new(target, 4096, storage: :file)
    c.instance_variable_set(:@target,target)
    c.instance_variable_set(:@drafter,draft)
    c.send(:checkpoint,19)
    entry = c.instance_variable_get(:@checkpoints).fetch(19)
    assert_equal 'abcdefghijklmn',c.instance_variable_get(:@spill).instance_variable_get(:@io).pread(14,0)
    assert_equal [target.snapshot,draft.snapshot],c.send(:saved_state,entry)
  ensure
    c&.close
  end

  def test_checkpoints_round_trip_through_the_file
    target = Struct.new(:position) do
      def state_bytes = 32
      def snapshot = [[format('%032d',position)], "history #{position}"]
    end.new
    c = cache(target)
    c.instance_variable_set(:@target,target)
    [8192, 16384, 20000].each do |pos|
      target.position = pos
      c.send(:checkpoint, pos)
    end
    table = c.instance_variable_get(:@checkpoints)
    # Only the newest position survives among non-multiples of the spacing.
    assert_equal [8192, 16384, 20000], table.keys
    table.each do |pos, entry|
      assert_equal [[[format('%032d', pos)], "history #{pos}"]], c.send(:saved_state, entry)
    end
    # A newer non-multiple replaces 20000 and reuses its slot.
    slot = table[20000].first.first
    target.position = 24000
    c.send(:checkpoint, 24000)
    table = c.instance_variable_get(:@checkpoints)
    assert_equal [8192, 16384, 24000], table.keys
    assert_equal slot, table[24000].first.first
    assert_equal [format('%032d', 24000)], c.send(:saved_state, table[24000]).first.first
    # Rewinding to the start finds no checkpoint and resets the target.
    assert_equal [], c.send(:saved_state, table[0])
  ensure
    c&.close
  end

  # Checkpoints thin out with distance from the tail. The kept set stays valid
  # as the tail advances, so a dropped position is never needed again, and a
  # rewind of d tokens re-prefills at most max(SPACING, GROWTH*d) tokens.
  def test_checkpoints_thin_out_geometrically_from_the_tail
    spacing = Citri::PromptCache::SPACING
    growth = Citri::PromptCache::GROWTH
    thin = Citri::PromptCache.method(:thin_checkpoints)
    {32 => 12, 128 => 16}.each do |blocks,limit|
      set = []
      tails = (1..blocks).flat_map { |i| [i*spacing-1234, i*spacing] }
      tails.each do |tail|
        kept = thin.(set,tail)
        assert_empty kept - set
        set = kept << tail
        # Every later tail accepts the current set without changes.
        assert_equal set - [tail], thin.(set - [tail],tail) if tail == tails.last
      end
      tail = tails.last
      assert_operator set.size, :<=, limit
      (spacing...tail).step(997) do |r|
        nearest = ([0] + set.select { |n| n <= r }).max
        assert_operator r-nearest, :<=, [spacing, growth*(tail-r)].max
      end
    end
  end

  def test_append_keeps_the_normal_end_of_prompt_checkpoint
    each_storage do |storage|
      c = cache(storage: storage)
      ids = Array.new(64_668, 1)
      assert_equal 0, warm(c, 'same', ids)
      assert_equal ids.length - 1, warm(c, 'same', ids + Array.new(83, 2))
      c
    end
  end

  def test_question_edge_survives_successive_edits
    each_storage do |storage|
      c = cache(storage: storage)
      [20_748, 64_668].each do |n|
        prefix = Array.new(n - 16, n)
        4.times do |i|
          ids = prefix + Array.new(16, i)
          expected = i.zero? ? 0 : ((n - 1 - 128) / 512) * 512
          assert_equal expected, warm(c, 'same', ids)
        end
      end
      c
    end
  end

  def test_short_prompt_and_early_edit
    each_storage do |storage|
      c = cache(storage: storage)
      ids = Array.new(12_002, 1)
      warm(c, 'same', ids)
      ids[-20] = 2
      assert_equal 8192, warm(c, 'same', ids)
      long = Array.new(20_748, 1)
      warm(c, 'same', long)
      long[100] = 2
      assert_equal 0, warm(c, 'same', long)
      assert_equal 0, warm(c, 'same', long, reuse: false)
      c
    end
  end

  # Asks c with a prompt whose system message ends at system_end, and returns the
  # tokens that it did not have to read.
  def chat(c, ids, system_end)
    c.generate(ids, 0, sampling: nil, seed: 1, reuse: true, system_end: system_end)
    c.cached_tokens
  end

  def positions(c) = c.instance_variable_get(:@checkpoints).keys
  def parked(c) = c.instance_variable_get(:@parked)

  # Notes the stops of c's prefill.
  def stops_of(c)
    [].tap { |stops| c.define_singleton_method(:prefill_segment) { |ids, pos, stop, timings| stops << stop; super(ids, pos, stop, timings) } }
  end

  def test_a_new_conversation_goes_on_from_the_system_message
    each_storage do |storage|
      # Before the first multiple of SPACING, and past others.
      [3000, 11_000, 17_000].each do |size|
        c = cache(storage: storage)
        stops = stops_of(c)
        system = Array.new(size) { |i| i % 7 }
        first = system + [10]*900
        assert_equal 0, chat(c, first, size)
        assert_includes stops, size
        assert_equal size, chat(c, system + [11]*900, size)
        assert_equal size, chat(c, system + [12]*900, size)
        # It stays when a conversation grows.
        [9000, 30_000, 70_000].each { |n| chat(c, system + [12]*n, size) }
        assert_includes positions(c), size
        assert_equal size, chat(c, system + [13]*900, size)
        # The conversations are all still there, though most of the short ones
        # is the system message that they share with the next.
        assert_equal first.size-1, chat(c, first, size)
        c.close
      end
      nil
    end
  end

  # The other checkpoints are those that there are without it.
  def test_the_system_message_adds_one_checkpoint
    prompts = [100, 9000, 20_000, 60_000, 60_500, 90_000].map { |n| [1]*3000 + [2]*n }
    tables = [nil, 3000].map do |system_end|
      c = cache
      prompts.map do |ids|
        chat(c, ids, system_end)
        positions(c).sort
      end
    ensure
      c&.close
    end
    assert_equal tables[0], tables[1].map { |table| table - [3000] }
    assert(tables[1].all? { |table| table.include?(3000) })
  end

  def test_when_there_is_no_checkpoint_of_the_system_message
    shortest = Citri::PromptCache::SHORTEST_SYSTEM
    [[nil], [0], [shortest-1], [4999], [5000], [9000], [3000, {reuse: false}], [3000, {ram_mib: 0}]].each do |system_end, options = {}|
      c = cache(ram_mib: options.fetch(:ram_mib, 1))
      stops = stops_of(c)
      c.generate([1]*5000, 0, sampling: nil, seed: 1, reuse: options.fetch(:reuse, true), system_end: system_end)
      assert_equal [4999], stops, [system_end, options].inspect
    ensure
      c&.close
    end
    c = cache
    stops = stops_of(c)
    chat(c, [1]*5000, shortest)
    assert_equal [shortest, 4999], stops
  ensure
    c&.close
  end

  def test_the_question_edge_after_a_long_system_message
    c = cache
    prompt = [1]*17_001 + [2]*6000
    assert_equal 0, chat(c, prompt + [3]*50, 17_001)
    edge = 17_001 + 11*512
    assert_equal edge, chat(c, prompt + [4]*50, 17_001)
    assert_equal edge, chat(c, prompt + [5]*50, 17_001)
  ensure
    c&.close
  end

  # Of a long parked conversation, a new one takes the system message alone. That
  # is no use of the long one, which keeps its place among those to go.
  def test_a_long_parked_conversation_lends_its_system_message
    each_storage do |storage|
      c = cache(storage: storage, sessions: 4)
      long = [1]*3000 + [2]*60_000
      chat(c, long, 3000)
      chat(c, [5]*3000 + [6]*2000, 3000)
      chat(c, [7]*3000 + [8]*2000, 3000)
      assert_equal 3000, chat(c, [1]*3000 + [3]*500, 3000)
      assert_equal [1, 5, 7], parked(c).map { |entry| entry.tokens.first }
      assert_equal long.size-1, chat(c, long, 3000)
      c
    end
  end

  # A cache of so many bytes whose checkpoints take a million each.
  def with_large_states(storage, budget, **options)
    target = Target.new
    def target.state_bytes = 1_000_000
    def target.snapshot = [[[position,@tokens.sum].pack('Q2').ljust(1_000_000, '.')],@tokens.last]
    cache(target, storage: storage, **options).tap { |c| c.instance_variable_set(:@budget, budget) }
  end

  # The bytes that the cache really holds, of the live conversation too. In a
  # file, each slot in use has as many references as users.
  def held(c)
    entries = parked(c)
    states = entries.flat_map { |entry| [entry.state, *entry.checkpoints.values] } + c.instance_variable_get(:@checkpoints).values
    if (spill = c.instance_variable_get(:@spill))
      references = spill.instance_variable_get(:@refs).each_with_index.reject { |count, _| count.zero? }.to_h(&:reverse)
      assert_equal states.map { |slot, _| slot.first }.tally, references
    end
    states.uniq(&:object_id).size*1_000_000 + entries.sum { |entry| entry.tokens.size*16 }
  end

  # When the budget is short, all conversations lose the checkpoints that are
  # farthest from their end, but for that of the system message, before one of
  # them goes: to read a long one again takes minutes.
  def test_conversations_thin_out_before_one_goes
    least = Citri::PromptCache::LEAST
    each_storage do |storage|
      c = with_large_states(storage, 26_000_000, sessions: 8)
      asked = (1..3).map { |i| [i]*3000 + [i+10]*197_000 }
      asked.each do |ids|
        assert_equal 0, chat(c, ids, 3000)
        assert_operator held(c), :<=, 26_000_000
      end
      assert_equal [1, 2], parked(c).map { |entry| entry.tokens.first }
      parked(c).each do |entry|
        others = entry.checkpoints.keys - [3000, entry.tokens.size]
        assert_includes entry.checkpoints, 3000
        assert_operator others.size, :>=, least
        # From near for a changed question, and in proportion from farther back.
        assert_equal [188_416, 196_608, 199_680], others.last(3)
        [10_000, 30_000, 90_000].each do |back|
          from = entry.tokens.size-back
          assert_operator from - entry.checkpoints.keys.select { |n| n <= from }.max, :<=, 2*back
        end
      end
      asked.each { |ids| assert_equal ids.size-1, chat(c, ids, 3000) }
      assert_equal 3000, chat(c, [1]*3000 + [7]*100, 3000)
      c
    end
  end

  # A long conversation that waits for short ones stays as it is, and those keep
  # little more than their end, since they take seconds to read again.
  def test_short_conversations_give_up_more_for_a_long_one
    each_storage do |storage|
      c = with_large_states(storage, 16_000_000, sessions: 4)
      long = [1]*3000 + [2]*97_000
      chat(c, long, 3000)
      # Three that take turns.
      [15_000, 22_000, 30_000].each do |size|
        3.times do |i|
          chat(c, [5]*3000 + [i+10]*size, 3000)
          assert_operator held(c), :<=, 16_000_000
          assert_operator (parked(c).first.checkpoints.keys - [3000]).size, :>=, Citri::PromptCache::LEAST
        end
      end
      assert_equal long.size-1, chat(c, long, 3000)
      c
    end
  end

  # But a long one that is live gives up no more for short ones that are done.
  def test_a_long_conversation_gives_up_no_more_for_short_ones
    each_storage do |storage|
      c = with_large_states(storage, 14_000_000, sessions: 8)
      long = [1]*3000 + [2]*197_000
      3.times { |i| chat(c, [5]*3000 + [i+10]*30_000, 3000) }
      chat(c, long, 3000)
      assert_operator held(c), :<=, 14_000_000
      assert_operator (positions(c) - [3000]).size, :>=, Citri::PromptCache::LEAST
      assert_operator parked(c).size, :<, 3
      c
    end
  end

  # And the one that would go stays, if it fits with only its last.
  def test_the_one_that_would_go_gives_up_more_before
    each_storage do |storage|
      c = with_large_states(storage, 11_000_000, sessions: 8)
      asked = [100_000, 200_000].map { |size| [1]*3000 + [size]*(size-3000) }
      asked.each do |ids|
        chat(c, ids, 3000)
        assert_operator held(c), :<=, 11_000_000
      end
      assert_equal asked[0].size-1, chat(c, asked[0], 3000)
      c
    end
  end

  # That counts an answer, which has no checkpoints, and not what another has too.
  def test_what_would_have_to_be_read_again
    parked = Citri::PromptCache::Parked.new(nil, [1]*9000, nil, nil, {3000=>nil, 4096=>nil}, 0, 1, 3000, 0)
    assert_equal 9000, parked.loss
    parked.common = 4096
    assert_equal 4904, parked.loss
    # The live one, while its prompt is read.
    assert_equal 4096, Citri::PromptCache::Parked.new(nil, [], nil, nil, {3000=>nil, 4096=>nil}, 0, nil, 3000, 0).loss
  end

  # A branch that was left is as long as the conversation that goes on, but only
  # its end would have to be read again: that is not worth a checkpoint of it.
  def test_a_branch_that_was_left_costs_the_conversation_no_checkpoints
    each_storage do |storage|
      c = with_large_states(storage, 19_000_000, sessions: 8)
      long = [1]*3000 + [2]*197_000
      chat(c, long, 3000)
      chat(c, [5]*3000 + [6]*9000, 3000)
      chat(c, long.first(195_000) + [7]*2000, 3000)
      chat(c, [5]*3000 + [6]*30_000, 3000)
      assert_operator held(c), :<=, 19_000_000
      assert_equal 7, parked(c).last.tokens.last
      assert_operator (parked(c).last.checkpoints.keys - [3000]).size, :>=, Citri::PromptCache::LEAST
      c
    end
  end

  # The same if the first one goes on, and the other was left.
  def test_nor_does_a_branch_from_which_it_came_back
    each_storage do |storage|
      c = with_large_states(storage, 60_000_000, sessions: 8)
      long = [1]*3000 + [2]*197_000
      chat(c, long, 3000)
      chat(c, [5]*3000 + [6]*9000, 3000)
      chat(c, long.first(195_000) + [7]*10_000, 3000)
      chat(c, [5]*3000 + [6]*10_000, 3000)
      assert_equal long.size-1, chat(c, long + [8]*100, 3000)
      c.instance_variable_set(:@budget, 19_000_000)
      chat(c, [5]*3000 + [6]*30_000, 3000)
      assert_operator held(c), :<=, 19_000_000
      assert_equal 8, parked(c).last.tokens.last
      assert_operator (parked(c).last.checkpoints.keys - [3000]).size, :>=, Citri::PromptCache::LEAST
      c
    end
  end

  # With no more to spare, the conversation used longest ago goes, and no other.
  def test_one_goes_when_none_can_thin_out_further
    each_storage do |storage|
      c = with_large_states(storage, 14_000_000, sessions: 8)
      asked = (1..3).map { |i| [i]*3000 + [i+10]*197_000 }
      asked.each do |ids|
        chat(c, ids, 3000)
        assert_operator held(c), :<=, 14_000_000
      end
      assert_equal [2], parked(c).map { |entry| entry.tokens.first }
      assert_equal [asked[1].size-1, asked[2].size-1, 0], asked.values_at(1, 2, 0).map { |ids| chat(c, ids, 3000) }
      c
    end
  end

  # Also one that comes back with more checkpoints than there is room for now.
  def test_a_conversation_that_comes_back_thins_out_too
    each_storage do |storage|
      c = with_large_states(storage, 40_000_000)
      long, short = [1]*3000 + [2]*197_000, [5]*5000
      [long, short].each { |ids| chat(c, ids, 3000) }
      assert_operator parked(c).first.checkpoints.size, :>, 8
      c.instance_variable_set(:@budget, 10_000_000)
      assert_equal long.size-1, chat(c, long, 3000)
      assert_operator held(c), :<=, 10_000_000
      assert_includes positions(c), 3000
      c
    end
  end

  # Many short conversations with the same instructions share the checkpoint at
  # the end of them, and take no more room for it than one.
  def test_a_shared_checkpoint_counts_once
    each_storage do |storage|
      c = with_large_states(storage, 24_000_000, sessions: 32)
      main = [1]*3000 + [2]*100_000
      chat(c, main, 3000)
      12.times { |i| assert_equal i.zero? ? 0 : 3000, chat(c, [5]*3000 + [i+10]*2000, 3000) }
      assert_operator held(c), :<=, 24_000_000
      assert_equal main.size-1, chat(c, main, 3000)
      c
    end
  end

  # What fails while a conversation lends its beginning does not cost that one.
  def test_a_failed_loan_keeps_the_lender
    each_storage do |storage|
      target = Target.new
      c = cache(target, storage: storage)
      long = [1]*3000 + [2]*60_000
      chat(c, long, 3000)
      chat(c, [5]*4000, 3000)
      failing(target) { assert_raises(IOError) { chat(c, [1]*3000 + [3]*500, 3000) } }
      assert_equal long.size-1, chat(c, long, 3000)
      c
    end
  end

  # Nor does what fails while a conversation comes back.
  def test_a_failed_return_keeps_the_conversation
    each_storage do |storage|
      target = Target.new
      c = cache(target, storage: storage)
      long = [1]*3000 + [2]*60_000
      chat(c, long, 3000)
      chat(c, [5]*4000, 3000)
      failing(target) { assert_raises(IOError) { chat(c, long, 3000) } }
      # No other has any of it.
      assert_equal [long.size-1, 3999], parked(c).map(&:loss)
      assert_equal long.size-1, chat(c, long, 3000)
      c
    end
  end

  # But not for ever: what fails again may be what is stored, and it would keep
  # the conversation from being read again.
  def test_a_return_that_fails_again_gives_up_the_conversation
    each_storage do |storage|
      target = Target.new
      c = cache(target, storage: storage)
      long = [1]*3000 + [2]*60_000
      chat(c, long, 3000)
      chat(c, [5]*4000, 3000)
      # In between it lends its beginning, so that the next failure is a first one.
      failing(target) { assert_raises(IOError) { chat(c, long, 3000) } }
      assert_equal 3000, chat(c, [1]*3000 + [3]*500, 3000)
      chat(c, [5]*4000, 3000)
      failing(target) do
        assert_raises(IOError) { chat(c, long, 3000) }
        assert_includes parked(c).map { |entry| entry.tokens.last }, 2
        assert_raises(IOError) { chat(c, long, 3000) }
        refute_includes parked(c).map { |entry| entry.tokens.last }, 2
      end
      assert_operator chat(c, long, 3000), :<=, 3000
      c
    end
  end

  # Nothing can be copied to the card while the block runs. The card is empty
  # after an error.
  def failing(target)
    target.define_singleton_method(:transfer_kv) do |n, kv, stored = nil|
      next super(n, kv, stored) unless stored
      rewind(0, nil)
      raise IOError, 'lost'
    end
    yield
  ensure
    target.singleton_class.remove_method(:transfer_kv)
  end

  # A conversation of which all is reused goes on in place.
  def test_no_copy_of_a_conversation_that_ends_with_the_system_message
    c = cache
    chat(c, [1]*3001, 3000)
    assert_equal 3000, c.instance_variable_get(:@target).position
    chat(c, [1]*3000 + [2]*100, 3000)
    assert_empty parked(c)
  ensure
    c&.close
  end

  # When the budget is short, the other checkpoints of a conversation go before
  # that of its system message, in the card and out of it.
  def test_the_system_message_outlasts_the_other_checkpoints
    each_storage do |storage|
      c = with_large_states(storage, 3_500_000)
      long = [1]*3000 + [2]*57_000
      chat(c, long, 3000)
      assert_equal 3, positions(c).size
      assert_equal [3000, 59_999], positions(c).values_at(0, -1)
      # Parked, there is room for its end, its K/V and one more, whatever the
      # system message of the request that takes its place.
      chat(c, [9], nil)
      assert_equal [3000, 59_999], parked(c).last.checkpoints.keys
      c
    end
  end

  # A target whose K/V files may be named and hold more after the K/V, as a
  # saved session does; the engines read their K/V from offset 0.
  class SessionTarget < Target
    def transfer_kv(n,kv,stored_tokens=nil)
      return super if kv.is_a?(Array) || !stored_tokens
      @rows = kv.pread(kv_bytes(n),0).unpack('Q*')
    end
  end

  class SessionCache < Cache
    attr_accessor :fingerprint
  end

  def test_a_saved_session_restores_in_another_cache
    Dir.mktmpdir do |dir|
      each_storage do |storage|
        ids = (1..20_000).to_a
        a = SessionCache.new(SessionTarget.new, storage: storage)
        a.fingerprint = 'model 1'
        warm(a, 'chat', ids)
        path = File.join(dir, "chat-#{storage}")
        tokens, bytes = a.save_session(path)
        assert_equal ids.size - 1, tokens
        assert_equal bytes, File.size(path)
        a.close
        b = SessionCache.new(SessionTarget.new, storage: storage)
        b.fingerprint = 'model 1'
        warm(b, 'other', [7, 8, 9])
        assert_equal [ids.size - 1, bytes], b.restore_session(path)
        # The live session continues where it was saved, and its checkpoints
        # still serve a rewind; the replaced session was parked.
        assert_equal ids.size - 1, warm(b, 'chat', ids + [5])
        assert_equal 8192, warm(b, 'chat', ids.first(9000) + [1, 2, 3])
        assert_equal 2, warm(b, 'other', [7, 8, 9])
        b
      end
    end
  end

  def test_restoring_a_session_checks_the_engine
    Dir.mktmpdir do |dir|
      a = SessionCache.new(SessionTarget.new, storage: :ram)
      a.fingerprint = 'model 1'
      warm(a, nil, [1, 2, 3])
      path = File.join(dir, 's')
      a.save_session(path)
      b = SessionCache.new(SessionTarget.new, storage: :ram)
      b.fingerprint = 'model 2'
      warm(b, nil, [4, 5])
      assert_raises(ArgumentError) { b.restore_session(path) }
      assert_equal [4, 5].first(1), b.instance_variable_get(:@target).tokens
      File.write(path, 'not a session')
      b.fingerprint = 'model 1'
      assert_raises(ArgumentError) { b.restore_session(path) }
      plain = cache(SessionTarget.new, storage: :ram)
      warm(plain, nil, [1, 2])
      assert_raises(ArgumentError) { plain.save_session(path) }
    end
  end

  def test_session_metadata_round_trips_as_tagged_json
    value = [nil, :reset, [1, 2.5, 'bytes'.b], {'k' => [true, false]}, -3]
    assert_equal value, Citri::SessionFile.decode(JSON.parse(JSON.generate(Citri::SessionFile.encode(value))))
    assert_raises(ArgumentError) { Citri::SessionFile.encode(Object.new) }
  end
end
