require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'webrick'
require_relative '../benchmarks/depth'

# The arithmetic of benchmarks/depth.rb, against a server with known times.
class DepthTest < Minitest::Test
  # Answers with 100 tokens in 1 s and 300 in 2 s, in turn, and reads 1,000
  # tokens a second. A token is four characters.
  def setup
    @requests, @refused = [], nil
    started = Queue.new
    @server = WEBrick::HTTPServer.new(Port: 0, BindAddress: '127.0.0.1', Logger: WEBrick::Log.new(File::NULL), AccessLog: [], StartCallback: -> { started << true })
    seen = 0
    @server.mount_proc('/v1/chat/completions') do |req, res|
      request = JSON.parse(req.body)
      @requests << request
      raise WEBrick::HTTPStatus[500] if @requests.size == @refused
      prompt = request['messages'].sum { |m| m['content'].size } / 4
      tokens, ms = @requests.size.odd? ? [101, 1000.0] : [301, 2000.0]
      timings = {prompt_n: prompt-seen, prompt_ms: (prompt-seen).to_f, cache_n: seen, predicted_n: tokens, predicted_ms: ms, draft_n: 900, draft_n_accepted: tokens-51}
      seen = prompt
      res.body = JSON.generate(usage: {prompt_tokens: prompt, completion_tokens: tokens}, timings: timings, choices: [{message: {content: 'x'}}])
    end
    @server.mount_proc('/props') { |_, res| res.body = JSON.generate(default_generation_settings: {n_ctx: 20_000}) }
    @thread = Thread.new { @server.start }
    started.pop
    @url = "http://127.0.0.1:#{@server.config[:Port]}"
  end

  def teardown
    @server.shutdown
    @thread.join
  end

  def test_the_rate_is_all_the_tokens_over_all_the_time
    answers = [{tokens: 100, seconds: 1.0, rounds: 50}, {tokens: 300, seconds: 2.0, rounds: 50}]
    summary = Depth.summary(answers)
    assert_in_delta 133.33, summary[:rate], 0.01
    assert_equal [100.0, 150.0], summary.values_at(:lowest, :highest)
    assert_in_delta 35.36, summary[:deviation], 0.01
    assert_in_delta 30.0, summary[:round_ms]
  end

  def test_it_reads_only_what_is_new_and_asks_every_question
    text = 'abcd'*50_000
    result = Depth.measure(@url, text, [1000, 5000], seeds: 2)
    assert_equal 2*Depth::QUESTIONS.size*2, @requests.size
    assert_equal [1, 2], @requests.map { |r| r['seed'] }.uniq.sort
    depths = result[:depths]
    assert_equal [1000, 5000], depths.map { |d| d[:wanted] }
    # It learns how many characters a token takes from the first one.
    assert_in_delta 1000, depths[0][:tokens], 150
    assert_in_delta 5000, depths[1][:tokens], 250
    assert_in_delta 133.33, depths[0][:rate], 0.01
    assert_in_delta 1000.0, depths[1][:read][:rate], 0.01
    # The second depth goes on from the first one's text.
    first, second = [@requests.first, @requests.last].map { |r| r['messages'].map { |m| m['content'] } }
    assert_equal first[0], second[0]
    assert_operator second.size, :>, first.size
  end

  # The program itself, with a folder of the given characters of source code.
  # Returns its lines, what it saved and what it said beside them.
  def program(depths, characters)
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p("#{dir}/node_modules/highlight.js") # a folder with a file's name
      File.write("#{dir}/a.rb", 'abcd'*(characters/4))
      output, said = capture_io do
        Depth.main([@url, '--depths', depths, '--text', dir, '--output', "#{dir}/out.json"])
      rescue SystemExit => e
        @status = e.status
      end
      [output.lines.drop(1).map(&:split), JSON.parse(File.read("#{dir}/out.json"))['depths'], said]
    end
  end

  def test_depths_that_the_server_or_the_text_has_no_room_for
    rows, saved, said = program('1000,5000,30000', 400_000)
    assert_equal 2, rows.size
    assert_equal [1000, 5000], saved.map { |depth| depth['wanted'] }
    assert_match(/30000.*20000/, said)
    rows, saved, said = program('1000,5000', 12_000)
    assert_equal 1, rows.size
    assert_equal 1, saved.size
    assert_match(/5000.*--text/, said)
  end

  def test_what_was_measured_before_an_error_is_kept
    @refused = 14
    rows, saved, said = program('1000,2000,3000', 100_000)
    assert_equal 2, rows.size
    assert_equal 2, saved.size
    assert_match(/the server answers 500/, said)
    refute_match(/depth\.rb:\d+/, said)
    assert_equal 1, @status
  end

  def test_a_text_that_is_too_short
    assert_raises(ArgumentError) { Depth.measure(@url, 'abcd'*100, [1000], seeds: 1) }
  end
end
