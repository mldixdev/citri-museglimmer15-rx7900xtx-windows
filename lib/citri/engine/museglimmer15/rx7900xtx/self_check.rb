require 'digest'
require 'fileutils'
require 'json'
require 'openssl'
require_relative 'base'
require_relative 'models'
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
    def run(wanted, key, model, context)
      return if wanted == false
      needed = prompt_tokens+rows.size
      return warn('citri: the graphics card is not checked: there are no known results for this model') unless knows?(model)
      return if wanted.nil? && passed?(key)
      return warn("citri: the graphics card is not checked: that takes a context of #{needed.to_s.sub(/(?=\d{3}\z)/, ',')} tokens") if context < needed
      warn "citri: checking what the graphics card computes#{', once for each driver' unless wanted}"
      begin
        difference = compare(yield.map { |row| read(row) }, rows, tolerance, MusePromptCache::CHECKED)
      rescue Failure => e
        raise "the graphics card does not compute what it should: #{e.message} (#{key}). The model's answers would be wrong. #{advice(model)}"
      rescue StandardError => e # from Vulkan, or a bug
        warn e.full_message(highlight: false) unless e.is_a?(RuntimeError)
        raise "the graphics card could not be checked: #{e.message} (#{key}). #{advice(model)}"
      end
      warn format('citri: it computes what it should (scores differ by %.3f on average)', difference)
      record(key)
    end

    # What the card wrote for a position, as in rows. There is no lead where the
    # server never needs a second token: for temperature 0 and a top-k of 1.
    def read(row)
      id, score, second = row.unpack(row.bytesize < 16 ? 'L<e' : 'L<ex4e')
      [id, score, second && score-second]
    end

    def advice(model)
      return "#{model} is damaged or another file: delete it and start again to download it" if damaged?(model)
      'Start again. If that does not help, set the clocks and voltages of the card to their defaults, and then install the driver that ' \
        'this port was tested with, Adrenalin 26.11.2. --disable-self-check starts without this check'
    end

    # Raises Failure unless the rows are the expected ones but for rounding,
    # which differs from driver to driver and swaps the first two tokens where
    # they are close. A driver may get one kernel of many wrong, so each of the
    # ways of computing (see MusePromptCache::CHECKED) counts for itself: the
    # leads of its tokens that did not come first, in sum, and the mean
    # differences of its scores and of its leads. Returns that of all scores.
    def compare(found, expected, tolerance, ways)
      count = expected.size
      raise Failure, "#{found.size} results instead of #{count}" unless found.size == count
      wrong = found.index { |_, *numbers| !numbers.compact.all?(&:finite?) }
      raise Failure, "the scores at position #{wrong+1} of #{count} are no numbers" if wrong
      pairs = found.zip(expected)
      ways.flat_map { |way| [way]*way.first }.zip(pairs).group_by(&:first).each { |way, all| compare_way(way, all.map(&:last), tolerance) }
      mean(pairs, 1)
    end

    def compare_way((tokens, rows), pairs, tolerance)
      way = if rows > tokens then "in trees of #{rows}" elsif rows == 1 then 'one at a time' else "#{rows} at a time" end
      same, others = pairs.partition { |(id, *), (right, *)| id == right }
      if others.sum { |_, (*, lead)| lead } > tolerance[:lead]
        (id, *), (right, *) = others.max_by { |_, (*, lead)| lead }
        raise Failure, "another token comes first at #{others.size} of the #{pairs.size} positions computed #{way} (#{id} instead of #{right})"
      end
      [['scores', mean(pairs, 1), tolerance[:score]], ['leads over the second token', mean(same.select { |(*, lead), _| lead }, 2), tolerance[:second]]].each do |what, difference, most|
        raise Failure, format('%s differ by %.3f on average, more than %.3f, at the positions computed %s', what, difference, most, way) if difference > most
      end
    end

    # The mean difference of a column.
    def mean(pairs, column) = pairs.empty? ? 0.0 : pairs.sum { |found, right| (found[column]-right[column]).abs } / pairs.size

    # The file that the rows hold for, by its size and its first 4 MiB. That
    # tells it from other models, but does not find damage.
    def model_file(model) = {size: File.size(model), start: Digest::SHA256.hexdigest(File.binread(model, 4 << 20))}
    def knows?(model) = model_file(model) == known[:model]

    # Whether a file that looks like the known model is not the one that Meta
    # published. It reads all of it.
    def damaged?(model)
      warn "citri: reading #{model} to see whether it is whole"
      OpenSSL::Digest::SHA256.file(model).hexdigest != Models::META_FILES.fetch(Models::PRESETS.fetch(Models::DEFAULT)[:model])[:sha256]
    end

    # What a pass holds for: a driver (see Compute.driver) and the kernels that
    # it compiles, of which there are others for a model that is not recoded.
    def key(driver, recoded, kernels: File.join(ROOT, 'build'))
      number = driver[:version]
      version = [number >> 22, number >> 12 & 0x3ff, number & 0xfff].join('.')
      shaders = Dir.glob('*.spv', base: kernels).sort.map { |name| Digest::SHA256.file(File.join(kernels, name)).hexdigest }
      "#{VERSION}, #{driver[:card]}, driver #{driver[:info]}, Vulkan #{version}, compiler #{driver[:cache].unpack1('H8')}, " \
        "kernels #{Digest::SHA256.hexdigest(shaders.join)[0, 12]}#{', not recoded' unless recoded}"
    end

    def record_file = File.join(ENV['LOCALAPPDATA'] || File.join(Dir.home, '.cache'), 'citri-museglimmer15-windows', 'self-check.json')

    def passes
      found = JSON.parse(File.read(record_file, encoding: 'UTF-8'))
      found.is_a?(Array) ? found.grep(String).select(&:valid_encoding?) : []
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
