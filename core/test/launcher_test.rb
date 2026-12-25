require 'minitest/autorun'
require 'minitest/mock'
require 'socket'
require_relative '../lib/citri/launcher'

# What the citri command says when it cannot start.
class LauncherTest < Minitest::Test
  class Engine
    class << self
      attr_accessor :made, :problem
    end

    def initialize(**)
      self.class.made = true
      raise self.class.problem if self.class.problem
    end

    def close; end
  end

  def run_citri(*argv, problem: nil)
    Engine.made, Engine.problem = false, problem
    status = 0
    _, error = capture_io do
      Citri::Launcher.stub(:load_engine, Engine) { Citri::Launcher.main(['-e', 'Fake', *argv]) }
    rescue SystemExit => e
      status = e.status
    end
    [status, error]
  end

  # llama.cpp's server uses 8080 too, and loading the model takes a while.
  def test_a_busy_port_is_named_before_the_engine_loads
    busy = TCPServer.new('127.0.0.1', 0)
    port = busy.addr[1]
    status, error = run_citri('--listen', port.to_s)
    assert_equal 1, status
    assert_equal "citri: port #{port} is in use by another program; close it or choose another port, for example --listen 9000\n", error
    refute Engine.made
  ensure
    busy&.close
  end

  def test_what_the_engine_or_the_system_refuses_comes_without_a_backtrace
    [RuntimeError.new('GPU memory is full'), IOError.new('the disk is full'), Errno::EACCES.new('model.gguf')].each do |problem|
      assert_equal [1, "citri: #{problem.message}\n"], run_citri(problem: problem)
    end
  end

  def test_a_bug_keeps_its_backtrace
    assert_raises(NoMethodError) { run_citri(problem: NoMethodError.new('a bug')) }
  end

  def test_open_is_an_option_of_the_launcher
    launcher, options = Citri::Launcher.parse(%w[-e Fake --listen --open --context-size 4096])
    assert_equal true, launcher[:open]
    assert_equal({context_size: '4096'}, options)
  end
end
