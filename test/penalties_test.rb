require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# The penalties and the recent tokens that they apply to, which the head's
# kernel reads for each row.
class PenaltiesTest < Minitest::Test
  Muse = Citri::Engine::MuseGlimmer15::RX7900XTX
  NONE = [0xffffffff]*Muse::Sampling::HISTORY
  SETTINGS = Muse::Sampling.new(presence_penalty: 0.5, repetition_penalty: 1.25)

  # What the kernel gets for these tokens, a pair of tokens and penalties for
  # each row, and the recent tokens after them.
  def written(sampling, history, ids, parents = nil, **options)
    head = Muse::MuseVerifierGraph.allocate
    head.instance_variable_set(:@penalty_input, 7)
    found = {}
    found.define_singleton_method(:[]=) { |at, size, data| store([at, size == data.bytesize], data) }
    after = head.write_penalties(found, sampling, history, ids, parents, **options)
    rows = found.fetch([7*4, true]).unpack('a264'*(found.values.first.bytesize/264))
    [rows.map { |row| [row.unpack('L<64'), row.unpack('e2', offset: 256)] }, after]
  end

  def tokens(*ids) = ids + NONE.drop(ids.size)

  def test_each_row_has_the_recent_tokens_and_the_penalties
    rows, after = written(SETTINGS, [5, 6], [7, 6, 8])
    assert_equal [[tokens(5, 6, 7), [0.5, 1.25]], [tokens(5, 6, 7), [0.5, 1.25]], [tokens(5, 6, 7, 8), [0.5, 1.25]]], rows
    assert_equal [5, 6, 7, 6, 8], after
  end

  def test_without_recent_tokens_nothing_is_penalized
    rows, after = written(Muse::Sampling.new, nil, [7, 6])
    assert_equal [[NONE, [0.0, 1.0]]]*2, rows
    assert_nil after
    assert_equal rows, written(nil, nil, [7, 6]).first
  end

  # Nine to fifteen tokens run as sixteen rows. The others must not have what an
  # earlier request left.
  def test_rows_beyond_the_tokens_have_none
    rows, after = written(SETTINGS, [5], [7], rows: 3)
    assert_equal [tokens(5, 7), NONE, NONE], rows.map(&:first)
    assert_equal [5, 7], after
    assert_equal [NONE]*3, written(SETTINGS, nil, [7], rows: 3).first.map(&:first)
  end
end
