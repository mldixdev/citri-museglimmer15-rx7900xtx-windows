require 'digest'
require 'fileutils'
require 'json'
require_relative 'base'
require_relative 'version'

class Citri::Engine::MuseGlimmer15::RX7900XTX
  # Reads a fixed text and compares what the card computes with what it
  # should, once for each graphics driver. Drivers compile the shaders, and
  # each its own way: twice while this port was made the results were wrong
  # without any error, and the model wrote on as if nothing had happened.
  module SelfCheck
    class Failure < StandardError; end

    # What is compared: see diagnostics/self-check-results, which writes it.
    FILE = File.join(__dir__, 'self_check.json')

    module_function

    def known = @known ||= JSON.parse(File.read(FILE), symbolize_names: true)
    def text = known[:text]
    # How many of the text's tokens are read as a prompt.
    def prompt_tokens = known[:prompt_tokens]
    # For each token after them, the likeliest next one, its score and its lead
    # over the second.
    def rows = known[:rows]
    # What passes (see compare).
    def tolerance = known[:tolerance]

    # Checks the rows that the block reads from the card (see
    # MusePromptCache#check_rows): with wanted nil if no check has passed for
    # the key, with true always, and with false never.
    def run(wanted, key, model)
      return if wanted == false || (wanted.nil? && passed?(key))
      return warn('citri: the graphics card is not checked: there are no known results for this model') unless knows?(model)
      warn "citri: checking what the graphics card computes#{', once for each driver' unless wanted}"
      begin
        difference = compare(yield.map { |row| row.unpack('L<e') }, rows, tolerance)
      rescue Failure => e
        raise "the graphics card does not compute what it should: #{e.message} (#{key}). The model's answers would be wrong. " \
              'This port was tested with Adrenalin 26.11.2. If starting again does not help, install that version. ' \
              '--disable-self-check starts without this check.'
      end
      warn format('citri: it computes what it should (scores differ by %.3f on average)', difference)
      record(key)
    end

    # Raises Failure unless the rows are the expected ones but for rounding,
    # which differs from driver to driver and swaps the first two tokens where
    # they are close. So the leads of the tokens that did not come first count,
    # in sum, and the mean difference of the scores, which it returns.
    def compare(found, expected, tolerance)
      count = expected.size
      raise Failure, "#{found.size} results instead of #{count}" unless found.size == count
      wrong = found.index { |_, score| !score.finite? }
      raise Failure, "the score at position #{wrong+1} of #{count} is #{found[wrong].last}" if wrong
      others = (0...count).select { |i| found[i].first != expected[i].first }
      if others.sum { |i| expected[i].last } > tolerance[:lead]
        clearest = others.max_by { |i| expected[i].last }
        raise Failure, "another token comes first at #{others.size} of #{count} positions " \
                       "(position #{clearest+1} is #{found[clearest].first} instead of #{expected[clearest].first})"
      end
      mean = found.zip(expected).sum { |(_, score), (_, right, _)| (score-right).abs } / count
      raise Failure, format('scores differ by %.3f on average, more than %.3f', mean, tolerance[:score]) if mean > tolerance[:score]
      mean
    end

    # The file that the rows hold for: its size and its first 4 MiB, which
    # describe the model and where its tensors are.
    def model_file(model) = {size: File.size(model), start: Digest::SHA256.hexdigest(File.binread(model, 4 << 20))}
    def knows?(model) = model_file(model) == known[:model]

    # What a pass holds for. driver: its ID and version, as Vulkan gives them.
    def key(driver, card, kernels: File.join(ROOT, 'build'))
      number = driver.last
      version = [number >> 22, number >> 12 & 0x3ff, number & 0xfff].join('.')
      shaders = Dir[File.join(kernels, '*.spv')].sort.map { |file| Digest::SHA256.file(file).hexdigest }
      "#{VERSION}, #{card}, Vulkan driver #{version}, kernels #{Digest::SHA256.hexdigest(shaders.join)[0, 12]}"
    end

    def record_file = File.join(ENV['LOCALAPPDATA'] || File.join(Dir.home, '.cache'), 'citri-museglimmer15-windows', 'self-check.json')

    def passes
      found = JSON.parse(File.read(record_file))
      found.is_a?(Array) ? found : []
    rescue SystemCallError, JSON::ParserError
      []
    end

    def passed?(key) = passes.include?(key)

    def record(key)
      kept = (passes | [key]).last(20)
      FileUtils.mkdir_p(File.dirname(record_file))
      File.write(record_file, JSON.pretty_generate(kept))
    rescue SystemCallError => e
      warn "citri: cannot remember it, so the card is checked again next time (#{e.message})"
    end
  end
end
