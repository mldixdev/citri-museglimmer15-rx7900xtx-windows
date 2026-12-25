require 'minitest/autorun'
require 'minitest/mock'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# The tokens of a prompt whose texts came before: the same, without tokenizing them again.
class TextTokensTest < Minitest::Test
  RX = Citri::Engine::MuseGlimmer15::RX7900XTX
  SPECIALS = [[900, '<|start|>', false], [901, '<|eot|>', false]].freeze

  def test_a_text_is_tokenized_once
    cache = RX::TextTokens.new
    assert_equal [1, 2], cache.fetch('ab') { [1, 2] }
    assert_equal [1, 2], cache.fetch('ab') { flunk 'tokenized again' }
    assert_equal [3], cache.fetch('b') { [3] }
  end

  def test_the_texts_used_longest_ago_go_first
    cache = RX::TextTokens.new(limit: 8)
    cache.fetch('aaaa') { [1] }
    cache.fetch('bbbb') { [2] }
    cache.fetch('aaaa') { flunk 'gone too early' }
    cache.fetch('cc') { [3] }
    cache.fetch('aaaa') { flunk 'the newer one went first' }
    again = false
    cache.fetch('bbbb') { again = true; [2] }
    assert again
  end

  def test_a_text_over_the_limit_is_not_kept
    cache = RX::TextTokens.new(limit: 3)
    cache.fetch('ab') { [1] }
    assert_equal [2], cache.fetch('abcd') { [2] }
    cache.fetch('ab') { flunk 'a text that does not fit took its place' }
  end

  # Longest first and from the left, whatever they start with; in a message's text, only the user-defined ones.
  def test_special_tokens_split_the_text
    specials = [[1, '<|ab|>c', false], [2, '<|ab|>', false], [3, '|>', false], [4, '<|', true], [5, 'z', false], [6, '', false]]
    ids = lambda do |marked|
      RX::Vocab.stub(:tokens, ->(_, text, *) { text == 'a' ? [97] : [text] }) { RX::Chat.tokens(nil, specials, marked.b) }
    end
    assert_equal [1, 'd', 2, 'x', 5, 5, 'y', 4, 'w', 3], ids.('<|ab|>cd<|ab|>xzzy<|w|>')
    assert_equal ['p', 4, 'ab|>z', 5, 'q'], ids.("p\xFF<|ab|>z\xFEzq")
    assert_equal ['none of them'], ids.('none of them')
    assert_equal [2, 2, 4], ids.('<|ab|><|ab|><|')
  end

  def test_the_next_prompt_tokenizes_only_its_new_text
    done = []
    tokens = lambda do |_, text, *|
      done << text unless text == 'a'
      text.bytes
    end
    first = "<|start|>\xFFhola <|eot|> mundo\xFE<|eot|>".b
    second = first + "<|start|>\xFFotra\xFE<|eot|>".b
    RX::Vocab.stub(:tokens, tokens) do
      cache = RX::TextTokens.new
      assert_equal RX::Chat.tokens(nil, SPECIALS, first), RX::Chat.tokens(nil, SPECIALS, first, cache)
      done.clear
      ids = RX::Chat.tokens(nil, SPECIALS, second, cache)
      assert_equal ['otra'], done
      assert_equal RX::Chat.tokens(nil, SPECIALS, second), ids
    end
  end
end
