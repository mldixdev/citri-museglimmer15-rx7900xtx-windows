# The portable Windows package: start.cmd and citri.cmd run the bundled Ruby on
# core\ and engine\. Adapted from rekaXua's package of Citron for Windows
# (https://github.com/rekaXua/citron_windows, MIT). Its extension is built for
# any x86-64 CPU with AVX2 instead of this machine's, holds the GCC and
# winpthreads runtimes, and does not name this machine's directories, so that
# the package runs without MSYS2. packaging\build.ps1 calls these tasks with the
# pinned tools.
require 'digest'

if WINDOWS
  RELEASE_NATIVE = 'build/release-native'
  RELEASE_NAME = 'citri-museglimmer15-windows-x64'
  RELEASE_DIR = "build/release/#{RELEASE_NAME}"
  EXTENSION = "citri_museglimmer15_rx7900xtx.#{RbConfig::CONFIG.fetch('DLEXT')}"
  # What the server needs of the gems beside Ruby's own library (base64 comes
  # with Ruby, as a gem).
  RELEASE_GEMS = %w[base64 rack rackup webrick].freeze

  def mingw = File.dirname(RubyInstaller::Runtime.msys2_installation.mingw_bin_path).tr('\\', '/')

  desc 'Build the extension of the portable Windows package'
  task release_native: :submodule do
    # Messages and assertions name source files.
    unnamed = "-ffile-prefix-map=#{Dir.pwd}=. -ffile-prefix-map=#{mingw}=mingw"
    sh 'cmake', '-S', 'ext/citri/engine/museglimmer15/rx7900xtx', '-B', RELEASE_NATIVE, '-G', 'Ninja', '-DCMAKE_BUILD_TYPE=Release',
       "-DRUBY_HEADER_HINT=#{RbConfig::CONFIG.fetch('rubyhdrdir')}",
       "-DRUBY_ARCH_HEADER_HINT=#{RbConfig::CONFIG.fetch('rubyarchhdrdir')}",
       "-DRUBY_DLEXT=#{RbConfig::CONFIG.fetch('DLEXT')}",
       "-DRUBY_LIBRARY=#{File.join(RbConfig::CONFIG.fetch('libdir'), RbConfig::CONFIG.fetch('LIBRUBY'))}",
       '-DGGML_NATIVE=OFF', '-DGGML_AVX=ON', '-DGGML_AVX2=ON', '-DGGML_FMA=ON', '-DGGML_F16C=ON', '-DGGML_BMI2=ON',
       "-DCMAKE_C_FLAGS=#{unnamed}", "-DCMAKE_CXX_FLAGS=#{unnamed}",
       # FindOpenMP picks libgomp's import library, which -static does not replace.
       '-DCMAKE_MODULE_LINKER_FLAGS=-static -s', "-DOpenMP_gomp_LIBRARY=#{mingw}/lib/libgomp.a"
    sh 'cmake', '--build', RELEASE_NATIVE, '--parallel', JOBS, '--target', File.basename(EXTENSION, '.*')
    # Windows and the graphics driver have these. Ruby's DLL is next to ruby.exe.
    system_dlls = /\A(api-ms-win-.*|kernel32|advapi32|user32|ws2_32|bcrypt|ole32|shell32|pdh|vulkan-1)\.dll\z/
    imports = `objdump -p #{RELEASE_NATIVE}/#{EXTENSION}`.scan(/DLL Name: (\S+)/).flatten.map(&:downcase)
    abort "Cannot read the imports of #{EXTENSION}" if imports.empty?
    missing = imports.grep_v(system_dlls) - ["#{RbConfig::CONFIG.fetch('RUBY_SO_NAME').downcase}.dll"]
    abort "#{EXTENSION} needs DLLs that the package does not have: #{missing.join(', ')}" unless missing.empty?
  end

  desc 'Build the shaders and compare them with the measured ones (packaging/shaders.sha256)'
  task release_shaders: :shaders do
    others = release_shaders.reject { |name, sha256| Digest::SHA256.file("build/#{name}").hexdigest == sha256 }
    abort "Not the shaders that were measured: #{others.keys.join(', ')}" unless others.empty?
  end

  # Names of the files in build/ and their SHA-256.
  def release_shaders = File.readlines('packaging/shaders.sha256', chomp: true).to_h { |line| line.split('  ').reverse }

  desc "Build the portable Windows package build/release/#{RELEASE_NAME}.zip"
  task windows_release: [:release_native, :release_shaders] do
    sh RbConfig.ruby, '-S', 'rake', '-C', 'core', 'chat_ui'
    rm_rf 'build/release'
    mkdir_p ["#{RELEASE_DIR}/engine/build/citri-native", "#{RELEASE_DIR}/core/build/citri-ui", "#{RELEASE_DIR}/licenses"]
    cp Dir['packaging/*.cmd'], RELEASE_DIR
    release_engine("#{RELEASE_DIR}/engine")
    cp_r %w[bin lib LICENSE].map { |name| "core/#{name}" }, "#{RELEASE_DIR}/core"
    cp_r %w[dist LICENSE].map { |name| "core/build/citri-ui/#{name}" }, "#{RELEASE_DIR}/core/build/citri-ui"
    release_ruby("#{RELEASE_DIR}/ruby")
    release_licenses("#{RELEASE_DIR}/licenses")
    commit = `git rev-parse HEAD`.strip
    commit += ', with changes' unless `git status --porcelain`.empty?
    version = File.read('lib/citri/engine/museglimmer15/rx7900xtx/version.rb')[/VERSION = '(.+?)'/, 1]
    readme = File.read('packaging/README.txt', encoding: 'UTF-8').gsub('@VERSION@', "v#{version}").gsub('@COMMIT@', commit)
    File.binwrite("#{RELEASE_DIR}/README.txt", readme.gsub("\n", "\r\n"))
    # Windows' own tar writes zip archives.
    zip = "#{RELEASE_NAME}.zip"
    sh File.join(ENV.fetch('SystemRoot', 'C:/Windows'), 'System32', 'tar.exe'), '-a', '-c', '-f', "build/release/#{zip}", '-C', 'build/release', RELEASE_NAME
    File.write("build/release/#{zip}.sha256", "#{Digest::SHA256.file("build/release/#{zip}").hexdigest}  #{zip}\n")
  end

  # The engine as in this repository, with what was built.
  def release_engine(dir)
    cp_r %w[bin lib benchmarks checks README.md LICENSE CREDITS.md].select { |name| File.exist?(name) }, dir
    release_shaders.each_key { |name| cp "build/#{name}", "#{dir}/build" }
    cp "#{RELEASE_NATIVE}/#{EXTENSION}", "#{dir}/build/citri-native"
  end

  # RubyInstaller without its Devkit, headers, documentation and other gems.
  def release_ruby(dir)
    top = RbConfig::TOPDIR
    gems = "lib/ruby/gems/#{RbConfig::CONFIG.fetch('ruby_version')}"
    mkdir_p ["#{dir}/bin", "#{dir}/#{gems}/gems", "#{dir}/#{gems}/specifications"]
    cp Dir["#{top}/bin/{ruby.exe,*.dll}"], "#{dir}/bin"
    cp_r "#{top}/bin/ruby_builtin_dlls", "#{dir}/bin"
    cp_r Dir["#{top}/lib/ruby/*"].reject { |path| path.end_with?('/gems') }, "#{dir}/lib/ruby"
    cp_r "#{top}/ssl", dir if File.directory?("#{top}/ssl")
    cp_r "#{top}/#{gems}/specifications/default", "#{dir}/#{gems}/specifications"
    RELEASE_GEMS.each do |name|
      spec = Dir["#{top}/#{gems}/specifications/#{name}-[0-9]*.gemspec"]
      abort "Install one version of the #{name} gem (packaging/toolchain.txt)" unless spec.size == 1
      cp spec, "#{dir}/#{gems}/specifications"
      cp_r "#{top}/#{gems}/gems/#{File.basename(spec.first, '.gemspec')}", "#{dir}/#{gems}/gems"
    end
  end

  def release_licenses(dir)
    gem = ->(file) { Dir["#{RbConfig::TOPDIR}/lib/ruby/gems/*/gems/#{file}"].fetch(0) }
    licenses = "#{mingw}/share/licenses"
    {
      'citri' => 'LICENSE', 'citri-core' => 'core/LICENSE', 'strata' => 'benchmarks/strata/LICENSE',
      'llama.cpp' => "#{LLAMA_SRC}/LICENSE", 'json.hpp' => "#{LLAMA_SRC}/licenses/LICENSE-jsonhpp",
      'gcc-GPL3' => "#{licenses}/libgcc/COPYING3", 'gcc-runtime-exception' => "#{licenses}/libgcc/COPYING.RUNTIME",
      'winpthreads' => "#{licenses}/winpthreads/COPYING", 'libwebp' => "#{licenses}/libwebp/COPYING",
      'rubyinstaller' => "#{RbConfig::TOPDIR}/LICENSE.txt",
      'rack' => gem.('rack-[0-9]*/MIT-LICENSE'), 'rackup' => gem.('rackup-*/license.md'), 'webrick' => gem.('webrick-*/LICENSE.txt'),
      'openssl' => Dir["#{licenses}/openssl/*"].fetch(0), 'libffi' => Dir["#{licenses}/libffi/*"].fetch(0), 'zlib' => Dir["#{licenses}/zlib/*"].fetch(0),
      'gmp-LGPL3' => "#{mingw}/../usr/share/licenses/libargp/COPYING.LESSERv3"
    }.each { |name, file| cp file, "#{dir}/#{name}.txt" }
    cp Dir['licenses/*.txt'], dir
  end
end
