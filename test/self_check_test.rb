require 'minitest/autorun'
require 'minitest/mock'
require 'tmpdir'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# What passes for a card that computes correctly, and when it is checked. No
# GPU: the rows come from here.
class SelfCheckTest < Minitest::Test
  Check = Citri::Engine::MuseGlimmer15::RX7900XTX::SelfCheck
  # The likeliest token after each position, its score and its lead.
  EXPECTED = [[11, 20.0, 5.0], [12, 18.0, 0.3], [13, 22.0, 1.0], [14, 19.0, 8.0], [15, 19.0, 0.9]].freeze
  RIGHT = EXPECTED.map { |id, score, _| [id, score] }.freeze

  def compare(rows) = Check.compare(rows, EXPECTED, {lead: 2.0, score: 0.1})

  def with(index, row) = RIGHT.dup.tap { |rows| rows[index] = row }

  def test_the_mean_difference_of_the_scores
    assert_equal 0.0, compare(RIGHT)
    assert_in_delta 0.05, compare(RIGHT.map { |id, score| [id, score - 0.05] })
  end

  def test_scores_that_are_off_on_average
    error = assert_raises(Check::Failure) { compare(RIGHT.map { |id, score| [id, score + 0.2] }) }
    assert_match(/0\.2/, error.message)
  end

  def test_another_token_where_the_lead_was_clear
    error = assert_raises(Check::Failure) { compare(with(3, [99, 19.0])) }
    assert_match(/1 of 5 positions/, error.message)
    assert_match(/position 4 is 99 instead of 14/, error.message)
  end

  # Rounding, which differs from driver to driver, swaps the first two there.
  def test_other_tokens_in_near_ties_are_no_error
    assert_equal 0.0, compare(with(1, [99, 18.0]))
    rows = with(1, [99, 18.0]).tap { |r| r[4] = [98, 19.0] }
    assert_equal 0.0, compare(rows)
    # Until they are too many.
    rows[2] = [97, 22.0]
    assert_match(/3 of 5 positions/, assert_raises(Check::Failure) { compare(rows) }.message)
  end

  def test_scores_that_are_no_numbers
    [Float::NAN, Float::INFINITY].each { |score| assert_raises(Check::Failure) { compare(with(0, [11, score])) } }
  end

  def test_missing_rows
    assert_raises(Check::Failure) { compare(RIGHT.first(3)) }
  end

  # Runs the check as an engine does; returns whether it read the card, and the messages.
  # The card gives candidates in order, each with its score.
  def run_check(wanted = nil, key: 'driver 1', known: true, off: 0)
    read = false
    rows = Check.rows.map { |id, score, lead| [id, score+off, 5, score+off-lead].pack('L<eL<e') }
    _, messages = capture_io do
      Check.stub(:knows?, known) { Check.run(wanted, key, 'model.gguf') { |*| read = true; rows } }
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

  def test_a_model_without_known_results
    in_new_profile do
      read, messages = run_check(known: false)
      refute read
      assert_match(/not checked/, messages)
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
      File.write(record, '{')
      assert run_check.first
      refute run_check.first
    end
  end

  def test_the_key_changes_with_the_driver_the_card_and_the_kernels
    keys = [[[1, 100], 'RX 7900 XTX'], [[1, 101], 'RX 7900 XTX'], [[1, 100], 'RX 7900 XT']].map { |driver, card| Check.key(driver, card) }
    assert_equal 3, keys.uniq.size
    # As AMD's software shows it.
    assert_match(/Vulkan driver 2\.0\.416,/, Check.key([1, 8_389_024], 'RX 7900 XTX'))
    assert_equal keys.first, Check.key([1, 100], 'RX 7900 XTX')
    Dir.mktmpdir do |dir|
      File.binwrite(File.join(dir, 'a.spv'), 'one')
      one = Check.key([1, 100], 'x', kernels: dir)
      File.binwrite(File.join(dir, 'a.spv'), 'two')
      refute_equal one, Check.key([1, 100], 'x', kernels: dir)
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
    assert_equal 64, Check.rows.size
    assert_equal 64, Citri::Engine::MuseGlimmer15::RX7900XTX::MusePromptCache::CHECKED_WINDOWS.sum
    assert_equal %i[lead score], Check.tolerance.keys
    assert Check.text.size > 5_000
    assert(Check.rows.all? { |id, score, lead| id.is_a?(Integer) && score.finite? && lead >= 0 })
  end
end
