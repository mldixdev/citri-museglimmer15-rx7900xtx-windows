require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx/muse_speculative'

# The draft tree holds the likeliest tokens and does not change what the
# target writes. CPU only, after draft_tree_test.rb by Enigma LABZ.
class DraftTreeTest < Minitest::Test
  M = Citri::Engine::MuseGlimmer15::RX7900XTX
  D = M::DFlash2
  VOCAB = 40
  M::Vocab.define_singleton_method(:eog?) { |_vocab, id| DraftTreeTest.ends.include?(id) }

  # The next token's logits depend on the last three tokens, so that a row
  # computed for the wrong path shows. A higher sharpness makes the drafter
  # surer.
  class << self
    attr_accessor :sharpness, :ends
    def logits(history)
      a, b, c = history.last(3)
      noise = Random.new(((a*1009+b)*1009+c)*7+1)
      sure = (a+b+c) % 3 != 0
      Array.new(VOCAB) { sharpness*(sure ? 11 : 2.5)*noise.rand }
    end
  end
  self.sharpness = 1
  self.ends = []

  def self.row(history)
    values = logits(history)
    values.each_index.sort_by { |i| -values[i] }.first(20).flat_map { |i| [i, values[i]] }.pack('L<e'*20)
  end

  # Rows as the GPU returns them: each one's history is its path in the tree.
  class Target
    attr_reader :tokens, :rounds, :branched, :widths
    def initialize(prompt, capacity) = (@tokens, @capacity, @rounds, @branched, @widths = prompt.dup, capacity, 0, 0, Hash.new(0))
    def position = @tokens.size

    def verify(ids, parents = nil)
      raise 'rows past the context write over other memory' if @tokens.size+ids.size > @capacity
      @ids = ids
      @widths[ids.size] += 1
      paths = []
      ids.each_with_index { |id, i| paths << ((i.zero? ? @tokens : paths[parents ? parents[i] : i-1]) + [id]) }
      paths.map { |path| DraftTreeTest.row(path) }
    end

    def commit(path)
      raise 'not a path' unless path.first.zero? && path.each_cons(2).all? { |a, b| a < b }
      @branched += 1 if path.last >= path.size
      @rounds += 1
      @tokens.concat(@ids.values_at(*path))
    end
  end

  # A noisy copy of the target's own scores along the lattice's transitions:
  # depth i knows the anchor and one predecessor.
  class Drafter
    attr_reader :rests, :flushes
    def initialize(target, noise) = (@target, @noise, @random, @rests, @flushes = target, noise, Random.new(3), 0, 0)
    def flush_injection = @flushes += 1

    def inject_path(position, path)
      raise 'features of the wrong rows' unless position+path.size == @target.position
    end

    def lattice(_pos, anchor)
      history = @target.tokens.last(2) + [anchor]
      @previous = [history]
      rows(M::MuseDrafter::PROPOSALS)
    end

    def rest_lattice
      @rests += 1
      rows(M::MuseDrafter::REST)
    end

    private

    def rows(size)
      size.times.map do
        # Sixteen candidates from the best histories' own distributions.
        best = DraftTreeTest.logits(@previous.first)
        ids = best.each_index.sort_by { |i| -best[i] - @noise*@random.rand }.first(16)
        scores = Array.new(16) do |k|
          values = DraftTreeTest.logits(@previous[k] || @previous.first)
          ids.map { |id| values[id] + @noise*(@random.rand-0.5) }
        end
        @previous = ids.map { |id| @previous.first.last(2) + [id] }
        ids.map(&:to_f).pack('e*') + scores.map { |r| r.pack('e*') }.join
      end.join
    end
  end

  # Copies for some rounds: the target's own likeliest tokens, one of them changed.
  class Copies
    attr_reader :tokens, :drafts
    def initialize(tokens) = (@tokens, @random, @drafts = tokens.dup, Random.new(5), 0)
    def push(id) = @tokens << id

    def propose(count)
      return if @random.rand < 0.3
      @drafts += 1
      history = @tokens.dup
      count.times do
        scores = DraftTreeTest.logits(history)
        history << scores.index(scores.max)
      end
      ids = history.last(count)
      ids[@random.rand(count)] = @random.rand(VOCAB)
      ids
    end
  end

  # A lattice whose level d has the candidates 100d...100d+15 with random
  # scores (or those the block gives), and which counts requests of its rest.
  class Lattice
    attr_reader :raw, :rests
    def initialize(random, scale = 8.0, &score)
      @rests = 0
      @raw = 15.times.map do |d|
        (0...16).map { |i| (d*100+i).to_f }.pack('e*') + Array.new(256) { |i| score ? score.call(d, i/16, i%16) : random.rand*scale }.pack('e*')
      end.join
    end
    def lattice(*) = @raw.byteslice(0, 7*1088)
    def rest_lattice = (@rests += 1; @raw.byteslice(7*1088, 8*1088))
  end

  def sampling(temperature) = M::Sampling.new(temperature: temperature, top_p: 0.95, top_k: 20)

  def decode(temperature, count, seed: 1, noise: 1.5, capacity: 10_000, width: 16, copy: nil)
    prompt = [3, 5, 8]
    target = Target.new(prompt, capacity)
    drafter = Drafter.new(target, noise)
    out = []
    s, rng = sampling(temperature), Random.new(seed)
    anchor = s.sample(DraftTreeTest.row(prompt), rng)
    M::MuseDFlash.decode(target, drafter, nil, anchor, count, capacity, width, s, rng, Random.new(9), D::MIN_SURVIVAL, copy: copy) { |id| out << id }
    [out, target, drafter]
  end

  def greedy(count)
    tokens = [3, 5, 8]
    count.times { l = DraftTreeTest.logits(tokens); tokens << l.index(l.max) }
    tokens.drop(3)
  end

  def test_greedy_output_is_the_targets_own
    out, target, drafter = decode(0.0, 600)
    assert_equal greedy(600), out
    assert_operator target.rounds, :<, 300
    assert_operator target.branched, :>, 20
    assert_equal 0, drafter.rests
  end

  # Long chains reach the proposals that a second run scores.
  def test_greedy_output_with_a_sure_drafter
    DraftTreeTest.sharpness = 20
    out, target, drafter = decode(0.0, 600)
    assert_equal greedy(600), out
    assert_operator drafter.rests, :>, 0
    assert_operator drafter.rests, :<, target.rounds
  ensure
    DraftTreeTest.sharpness = 1
  end

  # The check itself: a token found in any row, not in a child, must show.
  def test_following_a_row_of_another_branch_is_caught
    broken(:follow, lambda do |rows, s, rng|
      path = [0]
      loop do
        id = s.sample(rows[path.last], rng)
        row = (path.last+1...ids.size).find { |i| ids[i] == id }
        return [path, id, s] unless row
        path << row
      end
    end) { refute_equal greedy(600), decode(0.0, 600).first }
  end

  # Rows take consecutive cache slots: a tree must fit before the context's
  # end, where smaller ones and single rows go on.
  def test_the_last_rounds_fit_the_context
    capacity = 90
    out, target, = decode(0.0, capacity-3, capacity: capacity)
    assert_equal greedy(capacity-3), out
    assert_equal [16, 8, 1], target.widths.keys
  end

  # Copies too, whichever round before the end had one.
  def test_copied_rounds_fit_the_context
    (80..96).each do |capacity|
      copies = Copies.new([3, 5, 8])
      out, target, = decode(0.0, capacity-3, capacity: capacity, copy: copies)
      assert_equal greedy(capacity-3), out
      assert_equal capacity-1, target.position
      assert_operator copies.drafts, :>, 2
    end
  end

  def test_copied_drafts_do_not_change_the_output
    [0.0, 1.0].each do |temperature|
      8.times do |seed|
        copies = Copies.new([3, 5, 8])
        out, target, drafter = decode(temperature, 300, seed: seed, copy: copies)
        assert_equal decode(temperature, 300, seed: seed).first, out
        assert_equal [3, 5, 8, *out[0...-1]], target.tokens
        # The copies' own text is what the target holds, whoever drafted it.
        assert_equal target.tokens, copies.tokens
        assert_operator copies.drafts, :>, 30
        assert_equal copies.drafts, drafter.flushes
      end
    end
  end

  # The device does not check where rows write.
  def test_a_run_past_the_context_is_refused
    verifier = M::MuseVerifier.allocate
    verifier.instance_variable_set(:@capacity, 100)
    verifier.instance_variable_set(:@position, 90)
    assert_raises(RangeError) { verifier.verify([1]*11) }
  end

  # The target keeps the answer and nothing after it, so that the next turn's
  # prompt extends what is cached. An end token is not part of the answer,
  # and the last token before the limit has no K/V yet.
  def test_nothing_past_the_answer_is_committed
    past = Hash.new(0)
    %w[1 0].each do |trees|
      ENV['CITRI_DRAFT_TREE'] = trees
      40.times do |seed|
        [[[seed%VOCAB], 400], [[], 20+seed]].each do |ends, limit|
          DraftTreeTest.ends = ends
          out, target, = decode(1.0, limit, seed: seed)
          answer = [3, 5, 8] + out
          answer.pop if out.size == limit
          assert_equal [trees, answer], [trees, target.tokens]
          past[[trees, ends.any?]] += 1 if out.size > 8
        end
      end
    end
    assert_equal 4, past.size
    past.each_value { |n| assert_operator n, :>, 10 }
  ensure
    ENV.delete('CITRI_DRAFT_TREE')
    DraftTreeTest.ends = []
  end

  # Each row's penalties apply to its own path's tokens, as in a chain of
  # that path.
  def test_penalty_history_follows_the_path
    graph = M::MuseGlimmer.allocate
    graph.instance_variable_set(:@penalty_input, 0)
    write = lambda do |history, ids, parents|
      arena = {}
      arena.define_singleton_method(:[]=) { |_at, _size, data| store(:rows, data.unpack('L<*').each_slice(M::Sampling::HISTORY+2).to_a) }
      graph.write_penalties(arena, M::Sampling.new(presence_penalty: 0.5), history, ids, parents)
      arena.fetch(:rows)
    end
    history = (100...164).to_a
    ids = [1, 2, 3, 4, 5, 2, 7, 1]
    parents = [nil, 0, 1, 2, 1, 0, 5, 4]
    paths = []
    ids.each_with_index { |id, i| paths << ((i.zero? ? [] : paths[parents[i]]) + [id]) }
    rows = write.(history, ids, parents)
    paths.each_with_index { |path, i| assert_equal write.(history, path, nil).last, rows[i] }
    refute_equal write.(history, ids, nil), rows
  end

  # The probability of each child of a row, by the scores of its column.
  def chances(raw, level, column)
    scores = raw.byteslice(level*1088+64*(1+column), 64).unpack('e*')
    weights = scores.map { |v| Math.exp(v/D::Tree::TEMPERATURE) }
    weights.map { |w| w/weights.sum }
  end

  def test_the_tree_holds_the_likeliest_nodes
    random = Random.new(5)
    50.times do |k|
      # Peaked scores make long chains, which reach the other proposals.
      lattice = Lattice.new(random, k.even? ? 8.0 : 40.0)
      tree = D::Tree.new(lattice, 0, 7, 16)
      depth = lattice.rests.zero? ? 7 : 15
      # Every child of a node of the tree, by brute force: the best fifteen
      # are its nodes.
      reach, level, column = [1.0], [0], [0]
      tree.ids.drop(1).each_with_index do |id, i|
        parent = tree.parents[i+1]
        assert_operator parent, :<=, i
        assert_equal level[parent], id/100
        reach << reach[parent]*chances(lattice.raw, level[parent], column[parent])[id%100]
        level << level[parent]+1
        column << id%100
      end
      outside = (0...16).select { |i| level[i] < depth }.flat_map do |i|
        used = (1...16).select { |j| tree.parents[j] == i }.map { |j| column[j] }
        chances(lattice.raw, level[i], column[i]).each_with_index.reject { |_, c| used.include?(c) }.map { |v, _| reach[i]*v }
      end
      assert_equal 16, tree.ids.size
      # Nodes found before the rest was known may be less likely than later ones.
      assert_operator reach.min, :>=, outside.max-1e-9 if lattice.rests.zero?
      assert_equal 16, tree.ids.each_index.map { |i| [tree.parents[i], tree.ids[i]] }.uniq.size
      # The first rows are one path, by best children.
      best = (1...16).select { |i| tree.parents[i].zero? }.max_by { |i| reach[i] }
      assert_equal 1, best
      chain = (1...16).take_while { |i| tree.parents[i] == i-1 }
      chain.each { |i| assert_in_delta reach[i], (1...16).select { |j| tree.parents[j] == i-1 }.map { |j| reach[j] }.max, 1e-12 }
    end
  end

  def test_the_other_proposals_are_scored_only_for_sure_chains
    sure = Lattice.new(nil) { |_, _, succ| succ.zero? ? 20.0 : 0.0 }
    tree = D::Tree.new(sure, 0, 7, 16)
    assert_equal 1, sure.rests
    assert_equal [7, *(0...15).map { |d| d*100 }], tree.ids
    assert_equal [nil, *0...15], tree.parents
    unsure = Lattice.new(nil) { |_, _, succ| -succ*0.2 }
    D::Tree.new(unsure, 0, 7, 16)
    assert_equal 0, unsure.rests
  end

  def test_a_full_tree_does_not_score_the_other_proposals
    sure = Lattice.new(nil) { |_, _, succ| succ.zero? ? 20.0 : 0.0 }
    tree = D::Tree.new(sure, 0, 7, 8)
    assert_equal [7, *(0...7).map { |d| d*100 }], tree.ids
    assert_equal 0, sure.rests
  end

  # Attention makes sixteen rows cost more than eight as the context grows:
  # deep in it, only rows likely enough to be committed pay.
  def test_deep_contexts_take_sixteen_rows_only_for_likely_ones
    likely = -> { Lattice.new(nil) { |_, _, succ| succ.zero? ? 20.0 : 0.0 } }
    # Two alternatives at each position, one of them twice as likely.
    unsure = -> { Lattice.new(nil) { |_, _, succ| [1.04, 0.0][succ] || -20.0 } }
    sizes = ->(lattice) { [2_000, 60_000, 300_000, 500_000].map { |pos| D::Tree.new(lattice.call, pos, 7, 16).ids.size } }
    assert_equal [16, 16, 16, 16], sizes.(likely)
    assert_equal [16, 16, 8, 8], sizes.(unsure)
  end

  # The first eight rows are the tree that eight rows would hold.
  def test_a_shortened_tree_is_the_smaller_tree
    random = Random.new(11)
    20.times do
      lattice = Lattice.new(random, 4.0)
      short, eight = D::Tree.new(lattice, 500_000, 7, 16), D::Tree.new(lattice, 0, 7, 8)
      next unless short.ids.size == 8
      assert_equal eight.ids, short.ids
      assert_equal eight.parents, short.parents
    end
  end

  # Models whose matrices have no sixteen-row kernel verify eight rows.
  def test_trees_of_eight_rows
    out, target, drafter = decode(0.0, 300, width: 8)
    assert_equal greedy(300), out
    assert_equal [8], target.widths.keys
    assert_operator target.branched, :>, 10
    assert_equal 0, drafter.rests
  end

  def test_sampled_tokens_follow_the_target
    [0.7, 1.0].each { |t| assert_operator deviation(t, 40_000).abs, :<, 4 }
  end

  # The check itself: preferring the tree's own nodes must show.
  def test_preferring_the_draft_is_caught
    broken(:follow, lambda do |rows, s, rng|
      path = [0]
      loop do
        target = s.target(rows[path.last])
        kids = (path.last+1...ids.size).select { |i| parents[i] == path.last && target[ids[i]] }
        row = kids.first if kids.any? && rng.rand < 0.1
        id = row ? ids[row] : s.sample(rows[path.last], rng)
        row ||= kids.find { |i| ids[i] == id }
        return [path, id, s] unless row
        path << row
      end
    end) { assert_operator deviation(0.7, 40_000), :>, 10 }
  end

  private

  def broken(name, body)
    original = D::Tree.instance_method(name)
    verbose, $VERBOSE = $VERBOSE, nil
    D::Tree.define_method(name, &body)
    yield
  ensure
    D::Tree.define_method(name, original)
    $VERBOSE = verbose
  end

  Lazy = Struct.new(:paths, :make) { def [](i) = make.call(paths[i]) }
  Fixed = Struct.new(:rows) do
    def lattice(*) = rows.byteslice(0, 7*1088)
    def rest_lattice = rows.byteslice(7*1088, 8*1088)
  end

  def cached_row(history) = (@rows ||= {})[history.last(3)] ||= DraftTreeTest.row(history)

  def new_lattice(last)
    drafter = Drafter.new(Struct.new(:tokens).new(last.first(2)), 1.5)
    Fixed.new(drafter.lattice(0, last.last) + drafter.rest_lattice)
  end

  # Standard deviations between the first three committed tokens and the
  # target's distribution of them.
  def deviation(temperature, n)
    s = sampling(temperature)
    prompt = [3, 5, 8]
    seen = Hash.new(0)
    rng = Random.new(1)
    # The lattice does not depend on what is sampled: reuse a few trees per history.
    trees = Hash.new { |h, k| h[k] = Array.new(3) { D::Tree.new(new_lattice(k), 0, k.last, 16) } }
    n.times do |k|
      tokens = prompt.dup
      tokens << s.sample(cached_row(prompt), rng)
      while tokens.size < 7
        tree = trees[tokens.last(3)][k%3]
        paths = []
        tree.ids.each_with_index { |id, i| paths << (i.zero? ? tokens : paths[tree.parents[i]] + [id]) }
        path, id, = tree.follow(Lazy.new(paths, method(:cached_row)), s, rng)
        tokens.concat(tree.ids.values_at(*path.drop(1))) << id
      end
      seen[tokens[4, 3]] += 1
    end
    p = ->(history) { s.target(cached_row(history)) }
    expected = Hash.new(0.0)
    p.(prompt).each { |a, pa| p.(prompt+[a]).each { |b, pb| p.(prompt+[a, b]).each { |c, pc| p.(prompt+[a, b, c]).each { |d, pd| expected[[b, c, d]] += n*pa*pb*pc*pd } } } }
    assert_empty seen.keys-expected.keys
    big, small = expected.partition { |_, e| e >= 10 }
    chi = big.sum { |k, e| (seen[k]-e)**2/e }
    rest = small.sum(&:last)
    chi += (small.sum { |k, _| seen[k] }-rest)**2/rest if rest >= 10
    (chi-big.size)/Math.sqrt(2*big.size)
  end
end
