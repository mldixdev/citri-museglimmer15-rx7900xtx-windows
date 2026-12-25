require 'minitest/autorun'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'

# This repository holds the Citri core for Windows too. An installed citri
# gem, which is the original, must not take its place.
class LayoutTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  CORE = %w[hf_cache open_ai prompt_cache].map { |name| "#{name}.rb" }

  def test_the_core_is_this_repository_s_even_with_the_gem_installed
    Dir.mktmpdir do |home|
      lib = File.join(home, 'gems/citri-9.9.9/lib/citri')
      FileUtils.mkdir_p([lib, File.join(home, 'specifications')])
      CORE.each { |name| File.write(File.join(lib, name), "abort 'loaded the installed gem'") }
      File.write(File.join(home, 'specifications/citri-9.9.9.gemspec'), <<~SPEC)
        Gem::Specification.new do |s|
          s.name, s.version, s.summary, s.authors = 'citri', '9.9.9', 'x', ['x']
          s.require_paths = ['lib']
        end
      SPEC
      env = {'GEM_HOME' => home, 'GEM_PATH' => [home, Gem.default_dir].join(File::PATH_SEPARATOR), 'RUBYLIB' => nil, 'RUBYOPT' => nil}
      code = "require 'citri/engine/museglimmer15/rx7900xtx'; puts $LOADED_FEATURES.grep(%r{/citri/(hf_cache|open_ai|prompt_cache)\\.rb\\z})"
      out, status = Open3.capture2e(env, RbConfig.ruby, '-I', File.join(ROOT, 'lib'), '-e', code)
      assert status.success?, out
      assert_equal CORE.map { |name| File.join(ROOT, 'core/lib/citri', name) }, out.lines(chomp: true).sort
    end
  end

  def test_the_version_names_the_port
    require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'
    assert_equal '0.3.6-windows.1', Citri::Engine::MuseGlimmer15::RX7900XTX::VERSION
  end
end
