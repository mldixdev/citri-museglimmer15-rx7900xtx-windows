require 'minitest/autorun'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'

# The package's start.cmd and citri.cmd, in a folder with an awkward name and
# around a program that ends as each test says.
class StartCmdTest < Minitest::Test
  NAME = '100% x^y & (z) ñ'
  PROGRAM = <<~'RUBY'
    module Citri
      module Launcher
        def self.main(args)
          $stdout.binmode
          puts "ARGS #{args.inspect}", "GEMS #{Gem.path.inspect}"
          $stdout.flush
          exit!(args.last[/\Aexit=(-?\d+)\z/, 1].to_i)
        end
      end
    end
  RUBY

  def setup
    skip 'for Windows' unless Gem.win_platform?
    @dir = Dir.mktmpdir
    plain = File.join(@dir, 'plain')
    FileUtils.mkdir_p(File.join(plain, 'core/lib/citri'))
    FileUtils.cp(Dir[File.expand_path('../packaging/*.cmd', __dir__)], plain)
    File.write(File.join(plain, 'core/lib/citri/launcher.rb'), PROGRAM)
    system('cmd', '/c', 'mklink', '/J', "#{plain}/ruby".tr('/', '\\'), RbConfig::TOPDIR.tr('/', '\\'), out: File::NULL, exception: true)
    @folder = File.join(@dir, NAME)
    File.rename(plain, @folder)
    @pause = Open3.capture2e('cmd', '/c', 'pause', stdin_data: '').first.strip
  end

  def teardown
    return unless @dir
    Dir.rmdir("#{@folder}/ruby") # the link, not what it names
    FileUtils.remove_entry(@dir)
  end

  def run_cmd(name, *arguments, env: {})
    output, status = Open3.capture2e(env, File.join(@folder, name).tr('/', '\\'), *arguments, stdin_data: '')
    [output.force_encoding('UTF-8').scrub, status]
  end

  def test_start_works_in_a_folder_with_any_name
    output, status = run_cmd('start.cmd', '--context-size', '4096', 'exit=0')
    arguments = output[/^ARGS (.*)$/, 1]
    assert arguments, output
    assert_equal %w[-e MuseGlimmer15/RX7900XTX --listen --open --context-size 4096 exit=0], eval(arguments).drop(2)
    assert status.success?
    refute_includes output, @pause
  end

  def test_start_keeps_the_window_open_after_any_failure
    [1, -1_073_740_791].each do |ending| # an error, and an assertion that fails
      output, status = run_cmd('start.cmd', "exit=#{ending}")
      assert_includes output, @pause
      refute status.success?
    end
  end

  def test_it_says_when_the_program_stops_on_its_own
    assert_match(/^citri: .*-1073740791/, run_cmd('citri.cmd', 'exit=-1073740791').first)
    refute_match(/^citri: /, run_cmd('citri.cmd', 'exit=1').first)
  end

  def test_citri_does_not_wait_for_a_key
    output, status = run_cmd('citri.cmd', 'exit=1')
    refute_includes output, @pause
    assert_equal 1, status.exitstatus
  end

  def test_it_uses_only_the_gems_of_the_package
    gems = "lib/ruby/gems/#{RbConfig::CONFIG['ruby_version']}"
    output, = run_cmd('citri.cmd', 'exit=0', env: {'GEM_HOME' => 'C:\none', 'GEM_PATH' => 'C:\none', 'RUBYOPT' => '-rnothing'})
    paths = output[/^GEMS (.*)$/, 1]
    assert paths, output
    assert_equal [File.realpath("#{@folder}/ruby/#{gems}")], eval(paths).uniq
  end
end
