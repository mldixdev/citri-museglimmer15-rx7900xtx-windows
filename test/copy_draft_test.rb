# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# Drafts copied from the context. No GPU.
class CopyDraftTest < Minitest::Test
  M = Citri::Engine::MuseGlimmer15::RX7900XTX
  Copy = M::CopyDraft
  KEY = Copy::KEY

  def copy(tokens) = Copy.new.tap { |copy| copy.follow(tokens) }

  def test_proposes_what_followed_the_last_occurrence
    text = (1..KEY + 5).to_a
    draft = copy(text + [99])
    assert_nil draft.propose(7)
    (1..KEY).each { |id| draft.push(id) }
    assert_equal [*KEY + 1..KEY + 5, 99, 1], draft.propose(7)
    assert_equal [KEY + 1], draft.propose(1)
    assert_equal 2, draft.drafts
    # The newer of two occurrences.
    draft = copy(text + [99] + text.first(KEY) + [500, 501] + text.first(KEY))
    assert_equal [500, 501], draft.propose(2)
  end

  def test_needs_all_the_tokens_of_the_key
    text = (1..KEY + 5).to_a
    assert_nil copy(text + [99] + text[1, KEY - 1]).propose(7)
    assert_nil copy([]).propose(7)
  end

  def test_stops_before_an_image_position
    text = (1..KEY).to_a
    assert_equal [50], copy(text + [50, -1, 51] + text).propose(7)
    assert_nil copy(text + [-1, 51] + text).propose(7)
  end

  # The next request of a conversation repeats most of the tokens: only the
  # others are read again, and the result is that of a new index.
  def test_follows_a_conversation_from_request_to_request
    random = Random.new(3)
    text = Array.new(4_000) { random.rand(1..60) }
    draft = copy(text)
    requests = [text + Array.new(50) { random.rand(1..60) }, text.first(3_000) + text.first(700), text.first(10), [7, 8] + text, []]
    requests.each do |tokens|
      kept = tokens.zip(draft.tokens).take_while { |a, b| a == b }.size
      assert_equal tokens.size - kept, draft.follow(tokens)
      assert_equal tokens, draft.tokens
      40.times do |i|
        draft.push(text[i])
        proposal = draft.propose(9) or next
        at = (0..draft.tokens.size - KEY - 1).select { |j| draft.tokens[j, KEY] == draft.tokens.last(KEY) }
        assert_includes at.map { |j| draft.tokens[j + KEY, 9] }, proposal
      end
    end
  end

  # Taking a proposal must not make the next push copy all the tokens.
  def test_rounds_do_not_slow_down_with_the_context
    clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    text = Array.new(300_000) { |i| i % 180_000 }
    draft = copy(text)
    start = clock.()
    500.times { |i| draft.push((120_000 + i) % 180_000); refute_nil draft.propose(15) if i > KEY }
    assert_operator clock.() - start, :<, 0.2
  end

  # A copied draft commits what the target samples, whatever the copy holds.
  def test_a_chain_commits_the_targets_own_tokens
    chain = M::DFlash2::Chain.new([5, 6, 7, 8])
    assert_equal [nil, 0, 1, 2], chain.parents
    sampling = Struct.new(:wanted) do
      def sample(row, _) = wanted[row]
      def after_token(_) = self
    end
    path, id, = chain.follow([0, 1, 2, 3], sampling.new([6, 7, 9, 1]), nil)
    assert_equal [[0, 1, 2], 9], [path, id]
    path, id, = chain.follow([0, 1, 2, 3], sampling.new([6, 7, 8, 1]), nil)
    assert_equal [[0, 1, 2, 3], 1], [path, id]
  end

  # The rows of a table, a run of zeros: the copy goes on into itself.
  def test_a_text_that_repeats_a_short_piece_goes_on
    [1, 2, 5, KEY, KEY + 3].each do |period|
      piece = (1..period).to_a
      text = [90, 91] + piece*20
      assert_equal (piece*40)[0, 15], copy(text).propose(15), "period #{period}"
    end
    assert_equal [7, 7], copy([-1] + [7]*(KEY + 1)).propose(2)
  end

  # An answer that repeats a file, asked again: the file is still there to copy.
  def test_an_answer_that_is_gone_does_not_hide_what_it_copied
    file = (100..160).to_a
    prompt = [1, 2, *file, 3, 4]
    draft = copy(prompt)
    2.times do
      file.first(KEY).each { |id| draft.push(id) }
      assert_equal file[KEY, 15], draft.propose(15)
      file.drop(KEY).each { |id| draft.push(id) }
      assert_equal prompt.size, prompt.size + draft.follow(prompt)
    end
  end

  # Whatever it followed before, it proposes what a new one would.
  def test_proposes_as_one_that_only_saw_these_tokens
    random = Random.new(3)
    draft = Copy.new
    text = []
    proposed = 0
    400.times do
      case random.rand(4)
      when 0 then text = text.first(random.rand(text.size + 1))
      when 1 then text = Array.new(random.rand(60)) { random.rand(3) }
      end
      # Few different tokens, and pieces of the text again: many repeats.
      text += Array.new(random.rand(12)) { random.rand(3) } + text[random.rand(text.size + 1), 20].to_a
      cut = random.rand(text.size + 1)
      draft.follow(text.first(cut))
      text.drop(cut).each { |id| draft.push(id) }
      ids = copy(text).propose(15)
      proposed += 1 if ids
      ids ? assert_equal(ids, draft.propose(15)) : assert_nil(draft.propose(15))
    end
    assert_operator proposed, :>, 200
  end

  # A server follows one conversation after another for days.
  def test_forgets_the_conversations_before
    draft = Copy.new
    text = nil
    100.times do |n|
      text = (0...1000).map { |i| 10_000*n + i }
      draft.follow([1, 2, 3, *text])
    end
    assert_operator draft.instance_variable_get(:@follows).size, :<=, 1003
    draft.follow([1, 2, 3, *text, 7, *text.first(KEY)])
    assert_equal text[KEY, 5], draft.propose(5)
  end
end
