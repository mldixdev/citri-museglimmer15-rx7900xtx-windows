require 'minitest/autorun'
require 'minitest/mock'
require 'tmpdir'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# What passes for a card that computes correctly, and when it is checked. No
# GPU: the rows come from here.
class SelfCheckTest < Minitest::Test
  Check = Citri::Engine::MuseGlimmer15::RX7900XTX::SelfCheck
  Cache = Citri::Engine::MuseGlimmer15::RX7900XTX::MusePromptCache
  # The likeliest token after each position, its score and its lead.
  EXPECTED = [[11, 20.0, 5.0], [12, 18.0, 0.3], [13, 22.0, 1.0], [14, 19.0, 8.0], [15, 19.0, 0.9]].freeze
  RIGHT = EXPECTED
  # Three tokens one by one, and two at once.
  WAYS = [[1, 1]]*3 + [[2, 2]]

  def compare(rows, ways = WAYS) = Check.compare(rows, EXPECTED, {lead: 1.2, score: 0.1, second: 0.2}, ways)

  def with(index, row) = RIGHT.dup.tap { |rows| rows[index] = row }

  def test_the_mean_difference_of_the_scores
    assert_equal 0.0, compare(RIGHT)
    assert_in_delta 0.05, compare(RIGHT.map { |id, score, lead| [id, score - 0.05, lead] })
  end

  def test_scores_that_are_off_on_average
    error = assert_raises(Check::Failure) { compare(RIGHT.map { |id, score, lead| [id, score + 0.2, lead] }) }
    assert_match(/0\.2/, error.message)
  end

  # The model's answers are drawn from more than the first candidate.
  def test_second_candidates_that_are_off
    error = assert_raises(Check::Failure) { compare(RIGHT.map { |id, score, lead| [id, score, lead + 0.4] }) }
    assert_match(/second.*0\.4/, error.message)
    assert_equal 0.0, compare(with(1, [99, 18.0, 5.0]))
  end

  def test_another_token_where_the_lead_was_clear
    message = ->(*ways) { assert_raises(Check::Failure) { compare(with(3, [99, 19.0, 1.0]), *ways) }.message }
    assert_match(/1 of the 2 positions computed 2 at a time \(99 instead of 14\)/, message.call)
    assert_match(/1 of the 5 positions computed one at a time/, message.call([[1, 1]]*5))
    assert_match(/1 of the 2 positions computed in trees of 8/, message.call([[1, 1]]*3 + [[2, 8]]))
  end

  # A driver may get one kernel of many wrong.
  def test_a_way_of_computing_that_is_off_while_the_others_are_not
    rows = ->(score, lead) { RIGHT.first(3) + RIGHT.last(2).map { |id, right, first| [id, right+score, first+lead] } }
    assert_in_delta 0.036, compare(rows.call(0.09, 0))
    assert_match(/scores differ by 0\.150 .*2 at a time/, assert_raises(Check::Failure) { compare(rows.call(0.15, 0)) }.message)
    assert_match(/second.* by 0\.300 .*2 at a time/, assert_raises(Check::Failure) { compare(rows.call(0, 0.3)) }.message)
  end

  # Rounding, which differs from driver to driver, swaps the first two there.
  def test_other_tokens_in_near_ties_are_no_error
    assert_equal 0.0, compare(with(1, [99, 18.0, 0.1]))
    rows = with(1, [99, 18.0, 0.1]).tap { |r| r[4] = [98, 19.0, 0.1] }
    assert_equal 0.0, compare(rows)
    # Until they are too many.
    rows[2] = [97, 22.0, 0.1]
    assert_match(/2 of the 3 positions/, assert_raises(Check::Failure) { compare(rows) }.message)
  end

  def test_scores_that_are_no_numbers
    [Float::NAN, Float::INFINITY].each do |number|
      assert_raises(Check::Failure) { compare(with(0, [11, number, 5.0])) }
      assert_raises(Check::Failure) { compare(with(0, [11, 20.0, number])) }
    end
  end

  def test_missing_rows
    assert_raises(Check::Failure) { compare(RIGHT.first(3)) }
  end

  # Runs the check as an engine does; returns whether it read the card, and the messages.
  # The card gives candidates in order, each with its score.
  def run_check(wanted = nil, key: 'driver 1', known: true, off: 0, context: 262_144, damaged: false, error: nil)
    read = false
    rows = Check.rows.map { |id, score, lead| [id, score+off, 5, score+off-lead].pack('L<eL<e') }
    _, messages = capture_io do
      Check.stub(:knows?, known) do
        Check.stub(:damaged?, damaged) { Check.run(wanted, key, 'model.gguf', context) { |*| read = true; error ? raise(error) : rows } }
      end
    end
    [read, messages]
  end

  def in_new_profile
    before = ENV['LOCALAPPDATA']
    Dir.mktmpdir { |dir| ENV['LOCALAPPDATA'] = dir; yield dir }
  ensure
    ENV['LOCALAPPDATA'] = before
  end

  def test_a_card_is_checked_once_for_each_driver
    in_new_profile do
      assert run_check.first
      refute run_check.first
      assert run_check(key: 'driver 2').first
      refute run_check(key: 'driver 1').first
    end
  end

  def test_the_options_that_force_and_skip_it
    in_new_profile do
      refute run_check(false).first
      assert_match(/once for each driver/, run_check.last)
      2.times do
        read, messages = run_check(true)
        assert read
        refute_match(/once/, messages)
      end
    end
  end

  def test_a_failure_stops_the_start_and_is_not_remembered
    in_new_profile do
      error = assert_raises(RuntimeError) { run_check(off: 9) }
      assert_match(/driver 1/, error.message)
      assert_match(/26\.11\.2/, error.message)
      assert_match(/--disable-self-check/, error.message)
      assert run_check.first
    end
  end

  # Also after the default model passed with the same driver.
  def test_a_model_without_known_results
    in_new_profile do
      run_check
      read, messages = run_check(known: false)
      refute read
      assert_match(/not checked/, messages)
      assert_empty run_check(false, known: false).last
    end
  end

  def test_a_context_that_is_too_small_for_it
    in_new_profile do
      read, messages = run_check(context: Check.prompt_tokens+Check.rows.size-1)
      refute read
      assert_match(/\Acitri: [^\n]*not checked[^\n]*context of 3,3\d\d tokens\n\z/, messages)
      assert run_check(context: Check.prompt_tokens+Check.rows.size).first
    end
  end

  # The driver is not always to blame.
  def test_what_a_failure_advises
    in_new_profile do
      advice = ->(**options) { assert_raises(RuntimeError) { run_check(**options) }.message }
      assert_match(/clocks and voltage.*26\.11\.2/, advice.call(off: 9))
      refute_match(/damaged/, advice.call(off: 9))
      assert_match(/model\.gguf is damaged/, advice.call(off: 9, damaged: true))
      refute_match(/26\.11\.2/, advice.call(off: 9, damaged: true))
      lost = advice.call(error: RuntimeError.new('Vulkan returned -4'))
      assert_match(/Vulkan returned -4/, lost)
      assert_match(/clocks and voltage/, lost)
    end
  end

  # With temperature 0 or a top-k of 1 there is no second candidate.
  def test_a_server_with_a_single_candidate
    in_new_profile do
      rows = Check.rows.map { |id, score, _| [id, score].pack('L<e') }
      run = ->(key, found) { capture_io { Check.stub(:knows?, true) { Check.stub(:damaged?, false) { Check.run(nil, key, 'model.gguf', 262_144) { found } } } } }
      assert_match(/computes what it should/, run.call('driver 1', rows).last)
      wrong = rows.map { |row| [7, row.unpack1('@4e')].pack('L<e') }
      assert_match(/another token comes first/, assert_raises(RuntimeError) { run.call('driver 2', wrong) }.message)
    end
  end

  # There is always a way to start.
  def test_any_other_error_says_how_to_go_on_without_it
    in_new_profile do
      error = assert_raises(RuntimeError) { run_check(error: ArgumentError.new('x outside of string')) }
      assert_match(/x outside of string.*--disable-self-check/, error.message)
    end
  end

  def test_a_record_that_cannot_be_kept_or_read_is_no_error
    in_new_profile do |dir|
      File.write(File.join(dir, 'citri-museglimmer15-windows'), 'a file where the directory should be')
      read, messages = run_check
      assert read
      assert_match(/again next time/, messages)
    end
    in_new_profile do |dir|
      assert run_check.first
      record, = Dir[File.join(dir, '**', '*.json')]
      ['{', "[\"driver 1\xff\"]".b, '[1, null, {}]', '{}', ''].each do |content|
        File.binwrite(record, content)
        assert run_check.first
        refute run_check.first
      end
    end
  end

  DRIVER = {id: 1, version: 8_389_024, card: 'RX 7900 XTX', info: '26.11.2 (LLPC)', cache: "\x01\xff".b*8}.freeze

  # Two releases of a driver may have the same version of Vulkan.
  def test_the_key_changes_with_the_driver_the_card_and_the_kernels
    others = [{version: 8_389_025}, {card: 'RX 7900 XT'}, {info: '26.12.1 (LLPC)'}, {cache: "\x02".b*16}].map { |change| Check.key(DRIVER.merge(change), true) }
    assert_equal 6, [Check.key(DRIVER, true), Check.key(DRIVER, false), *others].uniq.size
    assert_match(/RX 7900 XTX, driver 26\.11\.2 \(LLPC\), Vulkan 2\.0\.416,/, Check.key(DRIVER, true))
    assert_equal Check.key(DRIVER, true), Check.key(DRIVER.dup, true)
    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, 'a.spv'), 'one')
      one = Check.key(DRIVER, true, kernels: dir)
      File.binwrite(File.join(dir, 'a.spv'), 'two')
      refute_equal one, Check.key(DRIVER, true, kernels: dir)
    end
  end

  def test_the_models_file
    Dir.mktmpdir do |dir|
      files = {'a' => 'one', 'b' => 'two', 'c' => 'one more'}.map { |name, bytes| File.join(dir, name).tap { |path| File.binwrite(path, bytes) } }
      assert_equal 3, files.map { |file| Check.model_file(file) }.uniq.size
      refute Check.knows?(files.first)
    end
  end

  def test_what_is_known
    assert_equal %i[lead score second], Check.tolerance.keys
    assert Check.text.size > 5_000
    assert(Check.rows.all? { |id, score, lead| id.is_a?(Integer) && score.finite? && lead >= 0 })
  end

  # A kernel that computes nothing right must not pass, whichever it is.
  def test_each_way_of_computing_weighs_more_than_what_is_tolerated
    leads = Check.rows.map(&:last)
    assert_equal leads.size, Cache::CHECKED.sum(&:first)
    Cache::CHECKED.map { |way| [way, leads.shift(way.first)] }.group_by(&:first).each do |way, parts|
      assert_operator parts.flat_map(&:last).sum, :>, 4*Check.tolerance[:lead], "#{way.first} tokens in #{way.last} rows"
      # Rounding alone gives a few some large differences.
      assert_operator parts.flat_map(&:last).size, :>=, 16
      # What it leaves in the cache is read again in the same way.
      assert_operator parts.size, :>=, 3
    end
    assert_equal [1, 2, 3, 4, 5, 6, 7, 8, 16], Cache::CHECKED.map(&:last).uniq.sort
  end

  # A target whose rows say which tokens they saw. Its commits may go wrong.
  class Target
    attr_reader :tokens, :penalties

    def initialize(commits: true)
      @tokens, @commits, @penalties = [7, 7, 7], commits, []
    end

    def rewind(position, _) = @tokens = @tokens.first(position)
    def prefill(ids) = @tokens.concat(ids)
    def step(id) = [saw([id]), @tokens << id].first

    def verify(ids, parents = nil)
      raise if @pending
      rows = []
      ids.each_with_index { |id, i| rows << [*(rows[parents ? parents[i] : i-1] if i.positive?), id] }
      @pending = ids
      rows.map { |row| saw(row) }
    end

    def commit(path)
      @tokens.concat(@commits ? @pending.values_at(*path) : @pending.first(path.size))
      @pending = nil
    end

    def without_penalties
      @off = true
      yield
    ensure
      @off = false
    end

    private

    def saw(ids) = (@penalties << !@off; @tokens+ids)
  end

  def check_rows(target)
    cache = Cache.allocate
    cache.instance_variable_set(:@target, target)
    ids = (100...100+3000+Cache::CHECKED.sum(&:first)).to_a
    [cache.check_rows(ids, 3000), (3000...ids.size).map { |last| ids[0..last] }]
  end

  def test_it_reads_the_whole_text_in_order_and_leaves_nothing_behind
    target = Target.new
    found, right = check_rows(target)
    assert_equal right, found
    assert_empty target.tokens
  end

  # They would change the scores of a card that computes well.
  def test_the_servers_penalties_do_not_count
    check_rows(target = Target.new)
    refute_includes target.penalties, true
  end

  # Where a draft that branches is accepted, K/V move.
  def test_a_commit_that_moves_nothing_shows_in_what_follows
    found, right = check_rows(Target.new(commits: false))
    first = Cache::CHECKED.index { |tokens, rows| rows > tokens }
    before = Cache::CHECKED.first(first+1).sum(&:first)
    assert_equal right.first(before), found.first(before)
    assert(found.zip(right).drop(before).none? { |a, b| a == b })
  end
end
