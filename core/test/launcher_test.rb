require 'fileutils'
require 'minitest/autorun'
require 'minitest/mock'
require 'open3'
require 'rbconfig'
require 'socket'
require 'timeout'
require 'tmpdir'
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
      Citri::Launcher.stub(:load_engine, Engine) { Timeout.timeout(30) { Citri::Launcher.main(['-e', 'Fake', *argv]) } }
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

  # Windows gives a program the port at all addresses of the PC also when another
  # program has it at one, and the browser would open that one's page.
  def test_a_port_that_is_busy_at_this_pcs_own_address
    busy = TCPServer.new('127.0.0.1', 0)
    status, error = run_citri('--listen', "0.0.0.0:#{busy.addr[1]}")
    assert_equal 1, status
    assert_match(/\Acitri: port \d+ is in use by another program/, error)
    refute Engine.made
  ensure
    busy&.close
  end

  def test_an_address_that_is_not_there
    %w[nohost.invalid:18200 192.0.2.1:18200].each do |address|
      status, error = run_citri('--listen', address)
      assert_equal 1, status
      assert_match(/\Acitri: cannot listen on #{Regexp.escape(address)}: [^\n]+\n\z/, error)
      refute Engine.made
    end
  end

  def test_what_the_engine_or_the_system_refuses_comes_without_a_backtrace
    [RuntimeError.new('GPU memory is full'), IOError.new('the disk is full'), Errno::EACCES.new('model.gguf')].each do |problem|
      assert_equal [1, "citri: #{problem.message}\n"], run_citri(problem: problem)
    end
  end

  def load_error(message, path) = LoadError.new(message).tap { |e| e.instance_variable_set(:@path, path); e.define_singleton_method(:path) { path } }

  # An engine that is not installed, and one whose extension does not load.
  def test_an_engine_that_cannot_be_loaded
    [['cannot load such file -- citri/engine/fake', 'citri/engine/fake', /add its lib with -I/],
     ['126: The module was not found - D:/x/engine.so', 'D:/x/engine.so', /vulkan-1\.dll/],
     ['4551: A policy blocked this file - D:/x/engine.so', 'D:/x/engine.so', /Smart App Control/]].each do |message, path, hint|
      _, error = capture_io do
        Citri::Launcher.stub(:load_engine, ->(*) { raise load_error(message, path) }) { Citri::Launcher.main(%w[-e Fake]) }
      rescue SystemExit
        nil
      end
      assert_includes error, message
      assert_match(hint, error)
      assert_equal 1, error.lines.size
    end
  end

  def test_a_bug_keeps_its_backtrace
    assert_raises(NoMethodError) { run_citri(problem: NoMethodError.new('a bug')) }
  end

  # On Windows, Ruby gives the command line in the console's code page.
  def test_folders_and_files_with_any_name
    Dir.mktmpdir do |tmp|
      dir = File.join(tmp, "Jos\u00e9 & co")
      FileUtils.mkdir_p("#{dir}/lib/citri/engine")
      FileUtils.cp_r(%w[bin lib].map { |name| File.expand_path("../#{name}", __dir__) }, "#{dir}/")
      File.write("#{dir}/lib/citri/engine/echo.rb", <<~RUBY)
        module Citri::Engine
          class Echo
            def initialize(model:) = raise("\#{model.encoding} \#{File.read(model)}")
          end
        end
      RUBY
      File.write("#{dir}/model \u00f1.gguf", 'found')
      output, = Open3.capture2e(RbConfig.ruby, "#{dir}/bin/citri", '-I', "#{dir}/lib", '-e', 'Echo', '--model', "#{dir}/model \u00f1.gguf")
      assert_equal "citri: UTF-8 found\n", output
    end
  end

  def test_open_is_an_option_of_the_launcher
    launcher, options = Citri::Launcher.parse(%w[-e Fake --listen --open --context-size 4096])
    assert_equal true, launcher[:open]
    assert_equal({context_size: '4096'}, options)
  end
end
