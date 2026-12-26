require 'etc'
require 'rbconfig'

JOBS = ENV.fetch('JOBS', [Etc.nprocessors, 8].min).to_s
NATIVE_BUILD = 'build/citri-native'
LLAMA_SRC = 'deps/llama.cpp'
LLAMA_BUILD = File.expand_path(ENV.fetch('LLAMA_BUILD', 'build/llama-vulkan'))
WINDOWS = Gem.win_platform?

# RubyInstaller: put its MSYS2 tools first on PATH, as `ridk enable` does.
# Their CMake builds with GCC and Ninja. Another CMake on PATH, such as the
# one from cmake.org, picks Visual Studio and MSVC instead of the MinGW GCC
# that built this Ruby.
RubyInstaller::Runtime.enable_msys_apps if WINDOWS && defined?(RubyInstaller::Runtime)

# From this, CMake knows the processor, and ggml which code to build for it. The
# shell of an MSYS2 that another one's has started does not pass it on.
ENV['PROCESSOR_ARCHITECTURE'] ||= 'AMD64' if WINDOWS

task :submodule do
  abort 'Initialize llama.cpp with git submodule update --init' unless File.file?("#{LLAMA_SRC}/CMakeLists.txt")
end

desc 'Build the Ruby extension with statically linked llama.cpp and ggml'
# GGML_NATIVE is explicit: gem install sets SOURCE_DATE_EPOCH, which turns it off.
task native: :submodule do
  options = []
  %w[RUBY_HEADER_DIR RUBY_ARCH_HEADER_DIR].each do |key|
    options << "-D#{key}=#{ENV.fetch(key)}" if ENV.key?(key)
  end
  # A Windows DLL must link Ruby's import library.
  options << "-DRUBY_LIBRARY=#{File.join(RbConfig::CONFIG.fetch('libdir'), RbConfig::CONFIG.fetch('LIBRUBY'))}" if WINDOWS
  # CITRI_VISION_GPU=0 builds without ggml's Vulkan backend, which takes most of the build's time, for --vision-device cpu.
  options << '-DCITRI_VISION_GPU=OFF' if ENV['CITRI_VISION_GPU'] == '0'
  sh 'cmake', '-S', 'ext/citri/engine/museglimmer15/rx7900xtx', '-B', NATIVE_BUILD, '-DCMAKE_BUILD_TYPE=Release', '-DGGML_NATIVE=ON',
     "-DRUBY_HEADER_HINT=#{RbConfig::CONFIG.fetch('rubyhdrdir')}",
     "-DRUBY_ARCH_HEADER_HINT=#{RbConfig::CONFIG.fetch('rubyarchhdrdir')}",
     "-DRUBY_DLEXT=#{RbConfig::CONFIG.fetch('DLEXT')}", *options
  sh 'cmake', '--build', NATIVE_BUILD, '--parallel', JOBS, '--target', 'citri_museglimmer15_rx7900xtx'
end

desc 'Compile Vulkan shaders and quantization tables'
task shaders: :submodule do
  sh 'make', '-f', 'ext/citri/engine/museglimmer15/rx7900xtx/shaders.mk', '-j', JOBS, "RUBY=#{RbConfig.ruby}", 'all'
end

desc 'Build Citri'
task compile: [:native, :shaders]
task default: :compile

desc 'Compile the extra shaders for diagnostics and experimental benchmark modes'
task diagnostics: :native do
  sh 'make', '-f', 'diagnostics/shaders.mk', '-j', JOBS, 'diagnostics'
end

desc 'Build the optional HIP compute-unit diagnostic'
task :hip do
  sh 'make', '-f', 'diagnostics/shaders.mk', 'build/bench-cu-split'
end

desc 'Build the optional llama.cpp Vulkan comparison tools (LLAMA_BUILD can select an existing build)'
task reference: :submodule do
  unless ENV.key?('LLAMA_BUILD')
    sh 'cmake', '-S', LLAMA_SRC, '-B', LLAMA_BUILD, '-DCMAKE_BUILD_TYPE=Release',
       '-DBUILD_SHARED_LIBS=ON', '-DGGML_VULKAN=ON', '-DLLAMA_BUILD_TESTS=OFF',
       '-DLLAMA_BUILD_EXAMPLES=ON', '-DLLAMA_BUILD_UI=OFF', '-DLLAMA_BUILD_APP=OFF'
    sh 'cmake', '--build', LLAMA_BUILD, '--parallel', JOBS, '--target', 'llama-debug', 'llama-completion', 'llama-server'
  end
  mkdir_p 'build'
  libdir = File.join(LLAMA_BUILD, 'bin')
  cxx = [ENV.fetch('CXX', 'c++'), '-O2', "-I#{LLAMA_SRC}/include", "-I#{LLAMA_SRC}/ggml/include"]
  libs = ["-L#{libdir}", "-Wl,-rpath,#{libdir}"]
  sh(*cxx, 'diagnostics/reference-logits.cpp', '-o', 'build/reference-logits', *libs, '-lllama', '-lggml', '-lggml-base')
  sh(*cxx, 'diagnostics/bench-matvec.cpp', '-o', 'build/bench-matvec', *libs, '-lggml-vulkan', '-lggml-base')
end

# With the extension that is there.
task :run_tests do
  Dir['{test,core/test}/*_test.rb'].sort.each { |file| ruby file }
end

desc 'Run the Ruby tests of the engine and of the core'
task test: [:native, :run_tests]
