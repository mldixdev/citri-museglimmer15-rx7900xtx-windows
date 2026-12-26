# The portable Windows package: start.cmd and citri.cmd run the bundled Ruby on
# core\ and engine\. Adapted from rekaXua's package of Citron for Windows
# (https://github.com/rekaXua/citron_windows, MIT). Its extension is built for
# any x86-64 CPU with AVX2 instead of this machine's, holds the GCC and
# winpthreads runtimes, and does not name this machine's directories, so that
# the package runs without MSYS2. packaging\build.ps1 calls these tasks with the
# pinned tools.
require 'digest'
require 'json'

if WINDOWS
  RELEASE_NATIVE = 'build/release-native'
  RELEASE_NAME = 'citri-museglimmer15-windows-x64'
  RELEASE_DIR = "build/release/#{RELEASE_NAME}"
  EXTENSION = "citri_museglimmer15_rx7900xtx.#{RbConfig::CONFIG.fetch('DLEXT')}"
  # What the server needs of the gems beside Ruby's own library (base64 comes
  # with Ruby, as a gem).
  RELEASE_GEMS = %w[base64 rack rackup webrick].freeze
  # Where core's chat_ui task builds the page.
  CHAT_PAGE = 'core/build/citri-ui/ui-src/apps/chat'

  def mingw = File.dirname(RubyInstaller::Runtime.msys2_installation.mingw_bin_path).tr('\\', '/')

  desc 'Build the extension of the portable Windows package'
  task release_native: :submodule do
    # Messages and assertions name source files.
    unnamed = %("-ffile-prefix-map=#{Dir.pwd}=." "-ffile-prefix-map=#{mingw}=mingw")
    # Nothing that an earlier run found: it may have been another PC's Vulkan SDK.
    sh 'cmake', '--fresh', '-S', 'ext/citri/engine/museglimmer15/rx7900xtx', '-B', RELEASE_NATIVE, '-G', 'Ninja', '-DCMAKE_BUILD_TYPE=Release',
       "-DRUBY_HEADER_HINT=#{RbConfig::CONFIG.fetch('rubyhdrdir')}",
       "-DRUBY_ARCH_HEADER_HINT=#{RbConfig::CONFIG.fetch('rubyarchhdrdir')}",
       "-DRUBY_DLEXT=#{RbConfig::CONFIG.fetch('DLEXT')}",
       "-DRUBY_LIBRARY=#{File.join(RbConfig::CONFIG.fetch('libdir'), RbConfig::CONFIG.fetch('LIBRUBY'))}",
       '-DGGML_NATIVE=OFF', '-DGGML_AVX=ON', '-DGGML_AVX2=ON', '-DGGML_FMA=ON', '-DGGML_F16C=ON', '-DGGML_BMI2=ON',
       "-DCMAKE_C_FLAGS=#{unnamed}", "-DCMAKE_CXX_FLAGS=#{unnamed}",
       # The pinned tools', even if this PC has a Vulkan SDK.
       "-DVulkan_INCLUDE_DIR=#{mingw}/include", "-DVulkan_LIBRARY=#{mingw}/lib/libvulkan-1.dll.a", "-DVulkan_GLSLC_EXECUTABLE=#{mingw}/bin/glslc.exe",
       # FindOpenMP picks libgomp's import library, which -static does not replace,
       # and no library at all from a folder with spaces.
       *%w[C CXX].flat_map { |language| ["-DOpenMP_#{language}_FLAGS=-fopenmp", "-DOpenMP_#{language}_LIB_NAMES=gomp;mingwthrd"] },
       "-DOpenMP_gomp_LIBRARY=#{mingw}/lib/libgomp.a", "-DOpenMP_mingwthrd_LIBRARY=#{mingw}/lib/libmingwthrd.a",
       # Without the time in it, the same source gives the same file anywhere.
       '-DCMAKE_MODULE_LINKER_FLAGS=-static -s -Wl,--no-insert-timestamp'
    # For a processor that it does not know, ggml ignores the options above.
    abort "ggml's code for the CPU would not use AVX2" unless File.read("#{RELEASE_NATIVE}/build.ninja").include?(' -mavx2 ')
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
    {'README.txt' => readme, 'CREDITS.txt' => File.read('CREDITS.md', encoding: 'UTF-8')}.each do |name, text|
      File.binwrite("#{RELEASE_DIR}/#{name}", text.gsub("\n", "\r\n"))
    end
    # Windows' own tar writes zip archives.
    zip = "#{RELEASE_NAME}.zip"
    sh File.join(ENV.fetch('SystemRoot', 'C:/Windows'), 'System32', 'tar.exe'), '-a', '-c', '-f', "build/release/#{zip}", '-C', 'build/release', RELEASE_NAME
    File.binwrite("build/release/#{zip}.sha256", "#{Digest::SHA256.file("build/release/#{zip}").hexdigest}  #{zip}\n")
  end

  desc 'List the npm packages of the chat page anew, for its licenses, after the submodule changes'
  task :chat_page_packages do
    maps = File.expand_path('build/chat-page-maps')
    rm_rf maps
    sh({'LLAMA_UI_OUT_DIR' => maps}, 'npx.cmd', 'vite', 'build', '--sourcemap', chdir: CHAT_PAGE)
    sources = Dir["#{maps}/**/*.map"].flat_map { |map| JSON.parse(File.read(map, encoding: 'UTF-8'))['sources'].to_a }
    styles = Dir["#{CHAT_PAGE}/src/**/*.css"].flat_map { |file| File.read(file, encoding: 'UTF-8').scan(/^@(?:import|plugin) '([^'.][^']*)'/) }.flatten
    names = (sources.filter_map { |source| source[%r{.*node_modules/(.+)}, 1] } + styles).map { |path| path[%r{\A(@[^/]+/)?[^/]+}] }.uniq.sort
    names.delete('@ggml-org/llama-brand') # it has a text of its own
    lock = Digest::SHA256.hexdigest(File.binread("#{CHAT_PAGE}/package-lock.json").gsub("\r\n", "\n"))
    File.binwrite('packaging/chat-page-packages.txt', "# Made by rake chat_page_packages: the package-lock.json of the chat page (its\n" \
                                                      "# SHA-256) and the npm packages whose code is in it.\n#{lock}\n#{names.join("\n")}\n")
    puts "#{names.size} packages"
  end

  # The engine as in this repository, with what was built.
  def release_engine(dir)
    cp_r %w[bin lib benchmarks checks LICENSE], dir
    release_shaders.each_key { |name| cp "build/#{name}", "#{dir}/build" }
    cp "#{RELEASE_NATIVE}/#{EXTENSION}", "#{dir}/build/citri-native"
  end

  # RubyInstaller without its Devkit, headers, documentation and other gems.
  def release_ruby(dir)
    top = RbConfig::TOPDIR
    gems = "lib/ruby/gems/#{RbConfig::CONFIG.fetch('ruby_version')}"
    mkdir_p ["#{dir}/bin", "#{dir}/#{gems}/gems", "#{dir}/#{gems}/specifications"]
    cp %W[ruby.exe #{RbConfig::CONFIG.fetch('RUBY_SO_NAME')}.dll].map { |name| "#{top}/bin/#{name}" }, "#{dir}/bin"
    cp_r "#{top}/bin/ruby_builtin_dlls", "#{dir}/bin"
    cp_r Dir["#{top}/lib/ruby/*"].reject { |path| path.end_with?('/gems') }, "#{dir}/lib/ruby"
    # It adds MSYS2's folders to those where Windows looks for DLLs, and this
    # user's own gems.
    rm Dir["#{dir}/lib/ruby/*/rubygems/defaults/operating_system.rb"]
    cp_r "#{top}/#{gems}/specifications/default", "#{dir}/#{gems}/specifications"
    RELEASE_GEMS.each do |name|
      spec = Dir["#{top}/#{gems}/specifications/#{name}-[0-9]*.gemspec"]
      abort "Install one version of the #{name} gem (packaging/toolchain.txt)" unless spec.size == 1
      cp spec, "#{dir}/#{gems}/specifications"
      cp_r "#{top}/#{gems}/gems/#{File.basename(spec.first, '.gemspec')}", "#{dir}/#{gems}/gems"
    end
  end

  # The texts that packaging/licenses.txt names.
  def release_licenses(dir)
    gem = ->(file) { Dir["#{RbConfig::TOPDIR}/lib/ruby/gems/*/gems/#{file}"].fetch(0) }
    licenses = "#{mingw}/share/licenses"
    brand = "#{CHAT_PAGE}/node_modules/@ggml-org/llama-brand"
    {
      'citri' => 'LICENSE', 'citri-core' => 'core/LICENSE', 'strata' => 'benchmarks/strata/LICENSE',
      'llama.cpp' => "#{LLAMA_SRC}/LICENSE",
      'shaderc' => "#{LLAMA_SRC}/licenses/LICENSE-shaderc", 'wuffs' => "#{LLAMA_SRC}/vendor/wuffs/LICENSE",
      'vulkan-headers' => "#{licenses}/vulkan-headers/LICENSE", 'mingw-w64-runtime' => "#{licenses}/crt/COPYING.MinGW-w64-runtime.txt",
      'chat-page' => "#{LLAMA_SRC}/ui/apps/chat/LICENSE",
      'nerdamer-prime' => %w[nerdamer-prime/LICENSE decimal.js/LICENCE.md big-integer/LICENSE].map { |file| "#{LLAMA_SRC}/ui/apps/chat/src/lib/vendors/#{file}" },
      'llama-fonts-OFL' => "#{LLAMA_SRC}/ui/lib/ui/src/lib/assets/fonts/OFL.txt",
      'llama-brand' => %w[LICENSE BRAND-USAGE.md].map { |file| "#{brand}/#{file}" },
      'gcc-GPL3' => "#{licenses}/libgcc/COPYING3", 'gcc-runtime-exception' => "#{licenses}/libgcc/COPYING.RUNTIME",
      'winpthreads' => "#{licenses}/winpthreads/COPYING", 'libwebp' => "#{licenses}/libwebp/COPYING",
      'rubyinstaller' => "#{RbConfig::TOPDIR}/LICENSE.txt",
      'rack' => gem.('rack-[0-9]*/MIT-LICENSE'), 'rackup' => gem.('rackup-*/license.md'), 'webrick' => gem.('webrick-*/LICENSE.txt'),
      'base64' => gem.('base64-*/LICENSE.txt'),
      'openssl' => Dir["#{licenses}/openssl/*"].fetch(0), 'libffi' => Dir["#{licenses}/libffi/*"].fetch(0), 'zlib' => Dir["#{licenses}/zlib/*"].fetch(0),
      'gmp-LGPL3' => "#{mingw}/../usr/share/licenses/libargp/COPYING.LESSERv3"
    }.each { |name, files| File.binwrite("#{dir}/#{name}.txt", Array(files).map { |file| File.binread(file) }.join("\n\n")) }
    # The notice at the top of a source file.
    notice = File.foreach("#{LLAMA_SRC}/ggml/src/ggml-cpu/llamafile/sgemm.cpp").take_while { |line| line.start_with?('//') }
    File.write("#{dir}/llamafile.txt", notice.map { |line| line.delete_prefix('//').delete_prefix(' ') }.join)
    File.write("#{dir}/chat-page-packages.txt", chat_page_licenses)
    cp Dir['licenses/*.txt'], dir
    File.binwrite("#{dir}/README.txt", File.read('packaging/licenses.txt', encoding: 'UTF-8').gsub("\n", "\r\n"))
  end

  # The licenses of the npm packages whose code is in the chat page, from the
  # list that the task chat_page_packages makes.
  def chat_page_licenses
    lock, *names = File.readlines('packaging/chat-page-packages.txt', chomp: true).grep_v(/\A(#|\z)/)
    lines = File.binread("#{CHAT_PAGE}/package-lock.json").gsub("\r\n", "\n")
    abort 'packaging/chat-page-packages.txt is of another chat page: rake chat_page_packages' unless Digest::SHA256.hexdigest(lines) == lock
    names.map do |name|
      dir = "#{CHAT_PAGE}/node_modules/#{name}"
      package = JSON.parse(File.read("#{dir}/package.json", encoding: 'UTF-8'))
      texts = Dir["#{dir}/*"].select { |file| File.file?(file) && File.basename(file).match?(/\A(LICEN[CS]E|COPYING|NOTICE)/i) }.sort.map { |file| File.read(file, encoding: 'UTF-8').strip }
      # Some packages have no more than its name.
      texts << ['Written by:', package['author'] || package['contributors'] || package.dig('repository', 'url') || package['repository']].join(' ') if texts.empty?
      "#{'=' * 79}\n#{name} #{package.fetch('version')}, license: #{package['license'] || 'see below'}\n#{'=' * 79}\n\n#{texts.join("\n\n")}\n\n"
    end.join
  end
end
