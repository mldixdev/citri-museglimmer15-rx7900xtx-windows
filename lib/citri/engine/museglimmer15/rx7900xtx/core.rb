require_relative 'version'
# The OpenAI helper and the prompt cache: this repository's core, which has
# the changes for Windows, even with the citri gem installed. The portable
# package has it beside the engine.
root = Citri::Engine::MuseGlimmer15::RX7900XTX::ROOT
core = %w[core/lib ../core/lib].map { |dir| File.expand_path(dir, root) }.find { |dir| File.file?(File.join(dir, 'citri/open_ai.rb')) }
raise LoadError, "no Citri core in #{root}" unless core
$LOAD_PATH.unshift(core)
require 'citri/open_ai'
require 'citri/prompt_cache'
require 'citri/hf_cache'
