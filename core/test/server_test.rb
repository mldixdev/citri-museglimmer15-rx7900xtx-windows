require 'minitest/autorun'
require 'minitest/mock'
require 'socket'
require 'timeout'
require 'tmpdir'
require_relative '../lib/citri/server'

class ServerTest < Minitest::Test
  # WEBrick's own listener sets SO_REUSEADDR, with which Windows lets a second
  # program bind a port that another one serves.
  def test_a_busy_port_is_refused
    busy = TCPServer.new('127.0.0.1', 0)
    Dir.mktmpdir do |ui|
      File.write(File.join(ui, 'index.html'), 'ui')
      Citri::Server.stub_const_ui(ui) do
        assert_raises(Errno::EADDRINUSE) do
          Timeout.timeout(5) { Citri::Server.run(Object.new, host: '127.0.0.1', port: busy.addr[1]) }
        end
      end
    end
  ensure
    busy&.close
  end

  def test_the_address_of_the_chat
    assert_equal %w[http://127.0.0.1:8080/ http://127.0.0.1:9000/ http://[::1]:9000/ http://[fe80::1]:9000/ http://nas:9000/],
                 [['127.0.0.1', 8080], ['0.0.0.0', 9000], ['::', 9000], ['fe80::1', 9000], ['nas', 9000]].map { |host, port| Citri::Server.url(host, port) }
  end

  def test_open_shows_the_chat_when_the_server_answers
    opened = []
    port = TCPServer.open('127.0.0.1', 0) { |probe| probe.addr[1] }
    browser = lambda do |url|
      opened << url
      TCPSocket.new('127.0.0.1', port).close # refused unless the server listens
      Thread.new { sleep 0.2; Rackup::Handler::WEBrick.shutdown }
    end
    Dir.mktmpdir do |ui|
      File.write(File.join(ui, 'index.html'), 'ui')
      Citri::Server.stub_const_ui(ui) do
        Citri::Server.stub(:show, browser) do
          capture_io { Timeout.timeout(10) { Citri::Server.run(Object.new, host: '127.0.0.1', port: port, open: true) } }
        end
      end
    end
    assert_equal ["http://127.0.0.1:#{port}/"], opened
  end

  # The engine gets the connection, with which it notices that a client that
  # waits for a reply in one piece is gone.
  def test_the_engine_can_see_its_client_leave
    seen = Queue.new
    engine = Object.new
    engine.define_singleton_method(:call) do |env|
      seen << env[Citri::OpenAI::CLIENT]
      seen << env[Citri::OpenAI::CLIENT].recv(1) # returns when the client closes the connection
      [200, {}, []]
    end
    port = TCPServer.open('127.0.0.1', 0) { |probe| probe.addr[1] }
    Dir.mktmpdir do |ui|
      File.write(File.join(ui, 'index.html'), 'ui')
      Citri::Server.stub_const_ui(ui) do
        capture_io do
          server = Thread.new { Citri::Server.run(engine, host: '127.0.0.1', port: port) }
          client = Timeout.timeout(5) { begin; TCPSocket.new('127.0.0.1', port); rescue SystemCallError; sleep 0.05; retry; end }
          client.write("GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
          assert_kind_of TCPSocket, Timeout.timeout(5) { seen.pop }
          client.close
          assert_includes [nil, ''], Timeout.timeout(5) { seen.pop }
        ensure
          Rackup::Handler::WEBrick.shutdown
          server.join(5) || server.kill
        end
      end
    end
  end

  # Windows' firewall asks about a program that listens at all addresses.
  def test_the_pcs_own_address_is_tried_first
    tried = []
    listen = lambda do |host, _|
      tried << host
      raise Errno::EADDRINUSE
    end
    TCPServer.stub(:new, listen) { assert_raises(ArgumentError) { Citri::Server.check('0.0.0.0', 8080) } }
    assert_equal ['127.0.0.1'], tried
  end

  def test_a_server_for_the_network_says_that_it_has_no_password
    assert_nil Citri::Server.warning('127.0.0.1', 8080)
    assert_nil Citri::Server.warning('::1', 8080)
    assert_match(/port 8080 .*no password/, Citri::Server.warning('0.0.0.0', 8080))
  end
end

# Serve another UI directory during a block.
def (Citri::Server).stub_const_ui(dir)
  original = method(:ui_dir)
  define_singleton_method(:ui_dir) { dir }
  yield
ensure
  define_singleton_method(:ui_dir, original)
end
