require 'minitest/autorun'
require 'json'
require 'open3'
require 'rbconfig'
require 'webrick'

# checks/soak.rb in a second instead of an hour, with servers that stay as they
# were and others that do not.
module ShortSoak
  # A server that knows the code of each conversation. The block may change the
  # answer: it gets the number of the request and whether it is the one that is
  # repeated.
  def soak(*options, context: nil)
    started, count = Queue.new, 0
    server = WEBrick::HTTPServer.new(Port: 0, BindAddress: '127.0.0.1', Logger: WEBrick::Log.new(File::NULL), AccessLog: [], StartCallback: -> { started << true })
    server.mount_proc('/props') { |_, res| res.body = JSON.generate(default_generation_settings: {n_ctx: context}) } if context
    server.mount_proc('/v1/chat/completions') do |req, res|
      text = JSON.parse(req.body)['messages'].map { |m| m['content'].to_s }.join("\n")
      answer = {text: text[/code of this task is (\S+)\./, 1].to_s, ms: 3000.0, status: 200}
      yield answer, count += 1, !text.include?('code of this task') if block_given?
      answer[:status] = 400 if context && text.size/4 > context
      res.status = answer[:status]
      res.body = "data: #{JSON.generate(choices: [{delta: {content: answer[:text]}, finish_reason: 'stop'}], usage: {prompt_tokens: text.size/4, completion_tokens: 301},
                                        timings: {prompt_n: 10, prompt_ms: 10.0, predicted_n: 301, predicted_ms: answer[:ms], draft_n: 1500, draft_n_accepted: 200})}\n\n"
    end
    thread = Thread.new { server.start }
    started.pop
    Open3.capture2e(RbConfig.ruby, File.expand_path('../checks/soak.rb', __dir__), "http://127.0.0.1:#{server.config[:Port]}", '--minutes', '0.03', '--every', '0.003', '--cut-after', '0', *options)
  ensure
    server&.shutdown
    thread&.join
  end
end

class SoakTest < Minitest::Test
  include ShortSoak
  parallelize_me!

  def test_a_server_that_stays_as_it_was
    output, status = soak('--tokens', '20000')
    assert_equal 0, status.exitstatus, output
    # 300 tokens in 100 rounds of 30 ms.
    assert_match(/\b30\.0 ms\/round\b/, output)
    assert_match(/^ok .*no request failed/, output)
    assert_match(/^ok .*every conversation kept its code/, output)
    assert_match(/began again/, output)
  end

  # As it starts where the card has less memory free.
  def test_a_server_with_a_smaller_context
    output, status = soak(context: 40_000)
    assert_equal 0, status.exitstatus, output
    assert_match(/began again/, output)
    output, status = soak(context: 16_384)
    assert_equal 1, status.exitstatus, output
    assert_match(/\A[^\n]*context of 32768 tokens[^\n]*16384\n\z/, output)
  end

  def test_a_server_that_becomes_slower
    output, status = soak { |answer, count, repeated| answer[:ms] += 40*count if repeated }
    assert_equal 1, status.exitstatus, output
    assert_match(/^FAIL .*speed/, output)
  end

  def test_a_server_that_forgets
    output, status = soak { |answer, count, _| answer[:text] = 'I do not know' if count > 10 }
    assert_equal 1, status.exitstatus, output
    assert_match(/^FAIL .*kept its code/, output)
  end

  def test_a_server_that_fails
    output, status = soak { |answer, count, _| answer[:status] = 500 if count == 12 }
    assert_equal 1, status.exitstatus, output
    assert_match(/^FAIL .*request/, output)
    assert_match(/it answers 500/, output)
  end
end

# The server is this process, so nothing else may run beside them.
class SoakMemoryTest < Minitest::Test
  include ShortSoak

  def setup = (skip 'for Windows' unless Gem.win_platform?)

  def test_a_server_that_keeps_its_size
    output, status = soak('--pid', Process.pid.to_s)
    assert_equal 0, status.exitstatus, output
    assert_match(/process [1-9]\d* MiB, [1-9]\d* handles/, output)
    assert_match(/^ok .*memory/, output)
  end

  def test_a_server_that_keeps_taking_memory
    kept = []
    output, status = soak('--pid', Process.pid.to_s) { kept << 'x'*30_000_000 }
    assert_equal 1, status.exitstatus, output
    assert_match(/^FAIL .*memory/, output)
  end
end
