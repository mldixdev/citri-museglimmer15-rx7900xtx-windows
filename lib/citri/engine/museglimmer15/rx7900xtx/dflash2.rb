require_relative 'base'
require_relative 'compute'
require_relative 'muse_drafter'

class Citri::Engine::MuseGlimmer15::RX7900XTX
  module DFlash2
    # For greedy decoding, estimate the chance of reaching each proposal and
    # trade the expected committed prefix against the measured whole-round cost.
    class AdaptiveWindow
      # Relative round costs seeded from the 7900 XTX Q4 width replay, including
      # drafting. Width five interpolates its neighbors; all widths learn online.
      RELATIVE_COST = [1.0,1.20,1.25,1.31,1.52,1.72,1.75,1.69].freeze
      attr_reader :shortened, :lengthened

      def initialize
        @hits = Array.new(8,0.0)
        @seen = Array.new(8,0.0)
        @cost = Array.new(8)
        @rounds = @shortened = @lengthened = 0
      end

      def choose(confidences,cutoff)
        baseline = confidences.index { |p| p < cutoff } || confidences.size
        count = baseline
        if @rounds >= 12
          survival = expected = 1.0
          rates = [1.0 / cost(0)]
          confidences.each_with_index do |p,i|
            bin = bucket(p)
            survival *= (@hits[bin]+6*p)/(@seen[bin]+6)
            expected += survival
            rates << expected / cost(i+1)
          end
          count = rates.each_index.max_by { |i| rates[i] }
        end
        @shortened += 1 if count < baseline
        @lengthened += 1 if count > baseline
        @selected = confidences.first(count)
        count
      end

      def observe(accepted,seconds)
        n = @selected.size
        unit = seconds/RELATIVE_COST.fetch(n)
        @unit = @unit ? 0.9*@unit+0.1*unit : unit
        @cost[n] = 0.8*cost(n)+0.2*seconds
        @rounds += 1
        @hits.map! { |v| v*0.97 }
        @seen.map! { |v| v*0.97 }
        # After the first rejection, later rows have a different history.
        @selected.first(accepted+1).each_with_index do |p,i|
          bin = bucket(p)
          @seen[bin] += 1
          @hits[bin] += 1 if i < accepted
        end
      end

      private

      def bucket(p) = [(p*8).to_i,7].min
      def cost(n) = @cost[n] || @unit*RELATIVE_COST.fetch(n)
    end

    # A round's draft: the anchor and the tokens most likely to be committed,
    # as a tree. Where the drafter is sure it is one long chain; where it
    # hesitates, several candidates share a position. It has sixteen rows, or
    # eight where the others would not pay. After the draft tree of Enigma
    # LABZ.
    class Tree
      # The selector's scores overstate its confidence. On recorded lattices
      # (code and prose, target temperature 1.0), 1.5 to 1.7 gave the most
      # tokens per round.
      TEMPERATURE = 1.5
      # Scoring the rest of the block costs 1.3 ms. It pays from this chance
      # of reaching the first row that needs it.
      REST_CHANCE = 0.05
      # The rows of a narrow round. More cost the target WIDE_MS more, and
      # WIDE_MS_PER_POSITION for each position before the round (its
      # full-context attention; verification at 2,048 to 131,072 positions with
      # AMD's Windows driver). They pay if they are likely to commit
      # TOKENS_PER_MS for that time: decoding's rate, 0.13, over the share
      # of the scores' chances that comes true, about 0.7.
      NARROW = 8
      WIDE_MS = 1.2
      WIDE_MS_PER_POSITION = 1.75e-5
      TOKENS_PER_MS = 0.18
      CANDIDATES = MuseDrafter::CANDIDATES
      ROW_BYTES = 4*MuseDrafter::LATTICE_WORDS

      # Rows in the order they are verified: ids[0] is the anchor, and row i
      # continues row parents[i] < i.
      attr_reader :ids, :parents

      # Each step adds the child with the best chance of being reached: the
      # product of the scores' probabilities along its path.
      def initialize(drafter, pos, anchor, size)
        @raw = drafter.lattice(pos, anchor)
        depth = @raw.bytesize/ROW_BYTES
        @columns = []
        ids, parents, levels, first = [anchor], [nil], [0], {}
        frontier = [children(0, 0, 0, 1.0)]
        waiting, chance_of_rest, gain = [], 0.0, 0.0
        while (best = frontier.max_by(&:first))
          chance, parent, weights, order, rank, scale = best
          column = order[rank]
          row = ids.size
          level = levels[parent]
          ids << column_ids(level)[column].to_i
          parents << parent
          levels << level+1
          first[parent] ||= row
          gain += chance if row >= NARROW
          break if ids.size == size
          if (following = order[rank+1])
            best[0], best[4] = scale*weights[following], rank+1
          else
            frontier.delete(best)
          end
          if level+1 < depth
            frontier << children(row, level+1, column, chance)
          elsif depth < MuseDrafter::BLOCK-1
            waiting << [row, level+1, column, chance]
            next if (chance_of_rest += chance) < REST_CHANCE
            @raw += drafter.rest_lattice
            depth = MuseDrafter::BLOCK-1
            frontier.concat(waiting.map { |node| children(*node) })
          end
        end
        if ids.size > NARROW && gain < TOKENS_PER_MS*(WIDE_MS + WIDE_MS_PER_POSITION*pos)
          ids, parents = ids.first(NARROW), parents.first(NARROW)
          first.delete_if { |_, row| row >= NARROW }
        end
        likeliest_first(ids, parents, first)
      end

      # The rows the target commits, from the anchor down, and the token after
      # them. Every token is a plain sample of the target's distribution; a
      # row only saves the pass that would have computed what follows it. So
      # the output does not depend on the draft at any temperature.
      def follow(rows, sampling, rng)
        path = [0]
        loop do
          id = sampling.sample(rows[path.last], rng)
          row = (path.last+1...@ids.size).find { |i| @parents[i] == path.last && @ids[i] == id }
          return [path, id, sampling] unless row
          sampling = sampling.after_token(id)
          path << row
        end
      end

      private

      # A frontier entry: the children of a row that chose this column of the
      # level before and is reached with the given chance, best first, and the
      # chance of the next one to add.
      def children(row, level, column, reach)
        scores = @raw.unpack('e16', offset: level*ROW_BYTES + 4*CANDIDATES*(1+column))
        peak = scores.max
        weights = scores.map { |v| Math.exp((v-peak)/TEMPERATURE) }
        scale = reach/weights.sum
        order = (0...CANDIDATES).sort_by { |i| -weights[i] }
        [scale*weights[order.first], row, weights, order, 0, scale]
      end

      def column_ids(level) = @columns[level] ||= @raw.unpack('e16', offset: level*ROW_BYTES)

      # The likeliest path takes the first rows, so that its K/V are in place
      # when the target commits it.
      def likeliest_first(ids, parents, first)
        order = [0]
        order << first[order.last] while first[order.last]
        order.concat((0...ids.size).to_a - order)
        place = order.each_with_index.to_h
        @ids = ids.values_at(*order)
        @parents = parents.values_at(*order).map { |row| row && place[row] }
      end
    end

    # Tokens copied from the context, as a tree of one branch.
    class Chain < Tree
      def initialize(ids)
        @ids, @parents = ids, [nil, *0...ids.size-1]
      end
    end

    # Whether rounds draft a Tree (CITRI_DRAFT_TREE=0 selects the chains of
    # propose, for comparison).
    def self.trees? = ENV['CITRI_DRAFT_TREE'] != '0'

    # A proposal counts only if verification accepts every one before it too:
    # the product of their confidences estimates that chance. Another row up
    # to eight costs little, so drafting stops only below MIN_SURVIVAL. Past
    # the rows scored first, a long round costs about a token, which pays
    # from LONG_SURVIVAL; its sixteen rows then cost the same however many
    # hold proposals, so it drafts them all.
    MIN_SURVIVAL = 0.1
    LONG_SURVIVAL = 0.5

    def self.propose(handle,pos,anchor,width,sampling,rng,min_survival,adaptive=nil)
      raw = handle.lattice(pos,anchor)
      predecessor = 0
      scored = 0 # the block's rows before raw's first
      survival = 1.0
      proposals = []
      confidences = [] if adaptive
      (width-1).times do |i|
        if (i-scored)*1088 == raw.bytesize
          # Score the rest of the block, or stop. As with the cutoff, the
          # choice precedes the next draw.
          break if survival < LONG_SURVIVAL
          raw, scored = handle.rest_lattice, i
        end
        row = (i-scored)*1088
        ids = raw.byteslice(row,64).unpack('e16').map(&:to_i)
        logits = raw.byteslice(row+64*(1+predecessor),64).unpack('e16')
        # Stop before drawing the next proposal, so all retained draws still
        # follow the q used by the rejection sampler. In greedy mode use the
        # untempered distribution for the confidence test.
        temp = sampling.temperature
        q = Sampling.distribution(ids,logits,temp)
        if adaptive || min_survival.positive?
          confidence = temp.zero? ? Sampling.distribution(ids,logits,1.0).values.max : q.values.max
          survival *= confidence
          break if !adaptive && scored.zero? && survival < min_survival
          confidences << confidence if adaptive
        end
        id = Sampling.draw(q,rng)
        predecessor = ids.index(id)
        proposals << [id,q]
        sampling = sampling.after_token(id)
      end
      adaptive ? proposals.first(adaptive.choose(confidences,min_survival)) : proposals
    end

    # Return accepted draft tokens plus one correction (or bonus) drawn from
    # the target. On rejection only the positive residual p-q carries mass.
    # Advance the phase only along the accepted prefix. The next round consumes
    # the correction or bonus as its anchor, including when it closes thinking.
    def self.accept(proposals,rows,sampling,rng)
      proposals.each_with_index do |(id,q),i|
        p = sampling.target(rows[i])
        if rng.rand*q.fetch(id)<p.fetch(id,0.0)
          sampling = sampling.after_token(id)
          next
        end
        residual = {}
        p.each { |token,v| residual[token] = [0.0,v-q.fetch(token,0.0)].max }
        return [i,Sampling.draw(residual,rng),sampling]
      end
      [proposals.size,sampling.sample(rows.last,rng),sampling]
    end
  end
end
