require_relative 'base'

class Citri::Engine::MuseGlimmer15::RX7900XTX
  # Drafts copied from the context: when the last KEY tokens occurred before,
  # the tokens that followed them then. Text that repeats the context, as an
  # edit or a rewrite of a file does, then needs no run of the drafter. After
  # bgieta's copy_draft.
  class CopyDraft
    # Rewriting a file of 160 lines went from 210 to 540 tokens/s, and others
    # that the drafter copies well stayed as they were. Over two long reviews,
    # simulated, 8 saved 1.0% and 2.4% of the time; 6 and 12 less, and 4 lost 10%.
    KEY = 8
    # A rolling hash of the last KEY tokens, small enough for Ruby's native
    # integers. propose compares the tokens, so a collision only costs a copy.
    MODULUS, BASE = 2**31-1, 1_103_515_245
    OLDEST = BASE.pow(KEY, MODULUS)
    BLOCK = 4096

    # drafts: how many it has proposed.
    attr_reader :tokens, :drafts

    # follows: for the hash of KEY tokens, how many tokens the context had up
    # to them the last time. For each token, the hash of the KEY up to it, and
    # what follows held for it before.
    def initialize
      @tokens, @follows, @hashes, @before = [], {}, [0], []
      @drafts = 0
    end

    # Takes TOKENS as the context. Those it already holds, from the start to
    # the first that differs, stay: a conversation's next request only adds
    # its new ones. Returns how many it read.
    def follow(tokens)
      kept = common_prefix(tokens)
      take_back while @tokens.size > kept
      kept.upto(tokens.size-1) { |i| push(tokens[i]) }
      tokens.size-kept
    end

    def push(id)
      @tokens << id
      size = @tokens.size
      hash = (@hashes.last*BASE + id - (size > KEY ? @tokens[size-KEY-1]*OLDEST : 0)) % MODULUS
      @hashes << hash
      # Where the tokens after these KEY will be: none yet for the newest.
      @before << (@follows[hash] if size >= KEY)
      @follows[hash] = size if size >= KEY
    end

    # At most count tokens to follow the ones so far, or nil.
    def propose(count)
      at, size = @before.last, @tokens.size
      return unless at && at < size && (1..KEY).all? { |i| @tokens[at-i] == @tokens[size-i] }
      # One by one: a slice would share the array's memory, and the next push
      # copy all of it. Past the newest token, the copy goes on into itself.
      # Negative ids are image positions, which only the prompt can hold.
      ids = []
      while ids.size < count
        from = at+ids.size
        id = from < size ? @tokens[from] : ids[from-size]
        break if id.negative?
        ids << id
      end
      return if ids.empty?
      @drafts += 1
      ids
    end

    private

    # As if the last token had not come: an answer that is gone must not hide
    # what it copied.
    def take_back
      hash, before = @hashes.pop, @before.pop
      if before
        @follows[hash] = before
      elsif @tokens.size >= KEY
        @follows.delete(hash)
      end
      @tokens.pop
    end

    def common_prefix(tokens)
      most = [tokens.size, @tokens.size].min
      at = 0
      at += BLOCK while at+BLOCK <= most && tokens[at, BLOCK] == @tokens[at, BLOCK]
      at += 1 while at < most && tokens[at] == @tokens[at]
      at
    end
  end
end
