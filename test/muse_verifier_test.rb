require 'minitest/autorun'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# The recent tokens that the output head's kernel gets for each row of a run,
# from the verifier's own bookkeeping. The card is a pretence.
class MuseVerifierTest < Minitest::Test
  M = Citri::Engine::MuseGlimmer15::RX7900XTX

  class Arena < Hash
    def []=(offset, _size, data)
      store(offset, data)
    end
    def [](_offset, size) = "\0"*size
  end
  Body = Struct.new(:input, :position, :depth, :path)

  def setup
    @original = %i[run_chain run_target].to_h { |name| [name, M::Compute.method(name)] }
    @original.each_key { |name| M::Compute.define_singleton_method(name) { |*| 0 } }
  end

  def teardown = @original.each { |name, method| M::Compute.define_singleton_method(name, method) }

  # A verifier that holds these tokens, for a request with a penalty.
  def verifier(tokens)
    head = M::MuseVerifierGraph.allocate
    { penalty_input: 7, position: 0, output: 0 }.each { |name, value| head.instance_variable_set("@#{name}", value) }
    @written = Arena.new
    rows = Object.new
    def rows.gather(_) = nil
    M::MuseVerifier.allocate.tap do |target|
      { active: [[Body.new(0, 0, nil, 0), nil, Arena.new], [head, nil, @written]], rows: rows, candidates: 64, width: 1,
        capacity: 4096, tokens: tokens.dup, position: tokens.size }.each { |name, value| target.instance_variable_set("@#{name}", value) }
      target.sampling = M::Sampling.new(presence_penalty: 0.5)
    end
  end

  # Those of each row in the run that the block makes.
  def recent
    @written.clear
    yield
    @written.fetch(7*4).unpack('L<*').each_slice(M::Sampling::HISTORY+2).map { |row| row.first(M::Sampling::HISTORY)-[0xffffffff] }
  end

  def test_a_row_has_the_tokens_of_its_own_branch
    target = verifier([5, 6])
    assert_equal [[5, 6, 7], [5, 6, 7, 8], [5, 6, 7, 9], [5, 6, 7, 9, 4]], recent { target.verify([7, 8, 9, 4], [nil, 0, 0, 2]) }
  end

  def test_what_is_accepted_stays_and_the_rest_goes
    target = verifier([5, 6])
    target.verify([7, 8, 9, 4], [nil, 0, 0, 2])
    target.commit([0, 2, 3])
    assert_equal [[5, 6, 7, 9, 4, 3]], recent { target.step(3) }
    assert_equal [[5, 6, 7, 9, 4, 3, 2]], recent { target.step(2) }
  end

  # Ten tokens run as sixteen rows.
  def test_every_row_that_runs_is_written
    target = verifier([5])
    rows = recent { target.verify((11..20).to_a) }
    assert_equal [16, [5, *11..20], [[]]*6], [rows.size, rows[9], rows.last(6)]
  end
end
