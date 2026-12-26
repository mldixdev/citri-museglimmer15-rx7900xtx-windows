require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'webrick'

# checks/server.rb must not pass a server that answers without doing anything.
class ServerChecksTest < Minitest::Test
  def with_server(answers)
    started = Queue.new
    server = WEBrick::HTTPServer.new(Port: 0, BindAddress: '127.0.0.1', Logger: WEBrick::Log.new(File::NULL), AccessLog: [], StartCallback: -> { started << true })
    answers.each { |path, body| server.mount_proc(path) { |_, res| res.body = body } }
    thread = Thread.new { server.start }
    started.pop
    yield "http://127.0.0.1:#{server.config[:Port]}"
  ensure
    server.shutdown
    thread.join
  end

  def checks(*arguments) = Open3.capture2e(RbConfig.ruby, File.expand_path('../checks/server.rb', __dir__), *arguments)

  def test_a_server_that_does_nothing_fails_every_check
    [[], ['--context-end']].each do |options|
      with_server('/' => "data: [DONE]\n\n", '/props' => '{"default_generation_settings":{"n_ctx":4096}}') do |url|
        output, status = checks(url, *options)
        assert_equal 1, status.exitstatus, output
        refute_match(/^ok/, output)
        assert_match(/^FAIL/, output)
        assert_match(/^0 of \d+ checks passed$/, output)
        refute_match(/^\s+from /, output)
      end
    end
  end

  def test_no_server
    port = TCPServer.open('127.0.0.1', 0) { |server| server.addr[1] }
    output, status = checks("http://127.0.0.1:#{port}")
    assert_equal 1, status.exitstatus
    assert_match(/\Ano server at .*\n\z/, output)
  end
end
