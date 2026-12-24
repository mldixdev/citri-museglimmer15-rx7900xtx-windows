require 'minitest/autorun'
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
end

# Serve another UI directory during a block.
def (Citri::Server).stub_const_ui(dir)
  original = method(:ui_dir)
  define_singleton_method(:ui_dir) { dir }
  yield
ensure
  define_singleton_method(:ui_dir, original)
end
