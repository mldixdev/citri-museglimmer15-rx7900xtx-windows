#!/usr/bin/env ruby
# Keeps a server busy the way coding agents do, for an hour, and says whether
# it stays as it was. Three conversations take turns and grow to 150,000 tokens
# each, with files to read, images, answers that are cut and questions about
# what was said at the start; then they begin again. Every five minutes one
# request is repeated and its speed noted. Exits with 1 if a request fails, a
# conversation loses what was said, or the server becomes slower or keeps
# taking memory.
#
#   ruby checks/soak.rb [http://127.0.0.1:8080] [--minutes 60] [--pid PID]
#   check.cmd soak [...], in the package
#
# --pid is the server's process, to watch its memory on Windows.
require 'optparse'
require_relative 'chat_server'

# The private memory of a Windows process in MiB, and its open handles.
module ProcessMemory
  module_function

  def read(pid)
    require 'fiddle'
    @kernel ||= Fiddle.dlopen('kernel32')
    pointer, int = Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT
    process = Fiddle::Function.new(@kernel['OpenProcess'], [int, int, int], pointer).call(0x1000, 0, pid) # to ask only
    raise "there is no process #{pid}" if process.null?
    counters, handles = [80].pack('L')+"\0"*76, "\0"*4 # PROCESS_MEMORY_COUNTERS_EX
    Fiddle::Function.new(@kernel['K32GetProcessMemoryInfo'], [pointer, pointer, int], int).call(process, counters, 80)
    Fiddle::Function.new(@kernel['GetProcessHandleCount'], [pointer, pointer], int).call(process, handles)
    Fiddle::Function.new(@kernel['CloseHandle'], [pointer], int).call(process)
    {process_mib: counters.unpack1('Q', offset: 72) >> 20, handles: handles.unpack1('L')}
  end
end

class Soak
  ROOT = File.expand_path('..', __dir__)
  FILES = Dir.glob('{lib,core/lib,../core/lib}/**/*.rb', base: ROOT).sort.map { |file| [File.basename(file), File.read(File.join(ROOT, file), encoding: 'UTF-8')] }.freeze
  IMAGE = "data:image/png;base64,#{[File.binread(File.join(__dir__, 'images/shapes-640x480.png'))].pack('m0')}".freeze
  READ_FILE = {type: 'function', function: {name: 'read_file', description: 'Read a text file of the project.',
                                            parameters: {type: 'object', properties: {path: {type: 'string'}}, required: ['path']}}}.freeze
  REPEATED = [{role: 'user', content: 'Write a Ruby class for a queue with a limit, with a comment for each method, and then three examples of how to use it.'}].freeze

  # A conversation that has a code of its own.
  Talk = Struct.new(:code, :messages, :tokens)

  # What the command line asks for.
  def self.main(args)
    options = {minutes: 60.0, every: 5.0, tokens: 150_000, cut_after: 1.0, pid: nil}
    OptionParser.new do |o|
      o.banner = 'Usage: ruby checks/soak.rb, or check.cmd soak, [http://127.0.0.1:8080] [options]'
      o.on('--minutes N', Float, 'How long (default 60)') { |v| options[:minutes] = v }
      o.on('--every N', Float, 'Minutes between two measurements (default 5)') { |v| options[:every] = v }
      o.on('--tokens N', Integer, 'Where a conversation begins again (default 150000)') { |v| options[:tokens] = v }
      o.on('--cut-after N', Float, 'Seconds, times one to four, until a request is cut (default 1)') { |v| options[:cut_after] = v }
      o.on('--pid PID', Integer, "The server's process, to watch its memory (Windows)") { |v| options[:pid] = v }
    end.parse!(args)
    server = ChatServer.find(args.first || 'http://127.0.0.1:8080')
    if (size = server.context_size)
      abort "this takes a context of 32768 tokens, and the server has one of #{size}" if size < 32_768
      # A turn adds up to 60,000 characters and an answer.
      options[:tokens] = [options[:tokens], size-24_000].min
    end
    exit(new(server, images: server.vision?, **options).run)
  rescue OptionParser::ParseError => e
    abort e.message
  end

  def initialize(server, minutes:, every:, tokens:, cut_after:, pid:, images:)
    @server, @minutes, @every, @tokens, @cut_after, @pid, @images = server, minutes, every, tokens, cut_after, pid, images
    @random = Random.new(7) # each run asks the same
    @failures, @forgotten, @turns, @read, @written, @begun = [], [], 0, 0, 0, 0
    @samples = []
  end

  # Whether all is well.
  def run
    @started = clock
    talks = Array.new(3) { begin_talk }
    sample
    until minutes >= @minutes
      talks.each_index do |i|
        if talks[i].tokens >= @tokens
          puts format('%6.1f min  a conversation of %d tokens began again', minutes, talks[i].tokens)
          talks[i] = begin_talk
        end
        turn(talks[i])
        sample if minutes-@samples.last[:minutes] >= @every
      end
    end
    sample
    report
  end

  private

  def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  def minutes = (clock-@started) / 60
  def user(content) = {role: 'user', content: content}

  def begin_talk
    code = format('%s-%04d', %w[AMBER BIRCH CORAL DELTA EMBER FJORD GROVE HAZEL].sample(random: @random), @random.rand(10_000))
    @begun += 1
    Talk.new(code, [{role: 'system', content: 'You are a coding agent. Answer briefly.'}, user("The code of this task is #{code}. Remember it. Say \"ready\".")], 0)
  end

  # One turn of an agent: what it asks for depends on chance.
  def turn(talk)
    @turns += 1
    case @random.rand(12)
    when 0, 1 then cut(talk)
    when 2 then @images ? show(talk) : read(talk)
    when 3, 4 then remember(talk)
    else read(talk)
    end
  rescue StandardError => e
    @failures << "#{e.class}: #{e.message}"
    puts format('%6.1f min  a request failed: %s', minutes, @failures.last)
    talk.tokens = @tokens # it begins again, in case that what it holds is the reason
  end

  # The result of a tool that the agent called: some of the project's files.
  def read(talk)
    name, text = FILES.sample(random: @random)
    call = {id: "call_#{@turns}", type: 'function', function: {name: 'read_file', arguments: JSON.generate(path: name)}}
    say(talk, {role: 'assistant', content: '', tool_calls: [call]}, {role: 'tool', tool_call_id: call[:id], content: text[0, 60_000]}, user("What is #{name} for? One sentence."))
  end

  def show(talk)
    say(talk, user([{type: 'image_url', image_url: {url: IMAGE}}, {type: 'text', text: 'Which text does the sign have?'}]))
  end

  def remember(talk)
    reply = say(talk, user('What is the code of this task? Only the code.'))
    return if (reply.text+reply.reasoning).include?(talk.code)
    @forgotten << "#{talk.code}: #{reply.text[0, 60].inspect}"
    puts format('%6.1f min  a conversation of %d tokens lost its code: %s', minutes, talk.tokens, @forgotten.last)
  end

  # Goes away in the middle of the reading or of the answer.
  def cut(talk)
    name, text = FILES.sample(random: @random)
    @server.abandon(talk.messages + [user("#{text[0, 60_000]}\n\nWrite a long story about #{name}.")], seconds: @cut_after*@random.rand(1.0..4.0))
  end

  def say(talk, *messages)
    talk.messages.concat(messages)
    reply = @server.chat(talk.messages, tools: [READ_FILE], tool_choice: 'none', max_completion_tokens: 400, seed: @turns)
    talk.messages << reply.message.except(:reasoning_content)
    talk.tokens = reply.prompt+reply.written
    @read += reply.prompt-reply.cached
    @written += reply.written
    reply
  end

  # The same request again, with its time per round of drafts, which does not
  # depend on how much of them the text accepts; and the memory in use.
  def sample
    timings = @server.chat(REPEATED, max_completion_tokens: 400).timings
    written = timings['predicted_n'].to_i-1
    rounds = written-timings['draft_n_accepted'].to_i
    sample = {minutes: minutes, round_ms: timings['predicted_ms'].to_f / rounds, rate: 1000.0*written / timings['predicted_ms']}
    sample.merge!(ProcessMemory.read(@pid)) if @pid
    sample[:card_mib] = card_memory
    @samples << sample
    puts format('%6.1f min  %d turns, %d tokens read, %d written; %.1f ms/round, %.0f tokens/s', sample[:minutes], @turns, @read, @written, sample[:round_ms], sample[:rate]) +
         (@pid ? format('; process %d MiB, %d handles', *sample.values_at(:process_mib, :handles)) : '') + (sample[:card_mib] ? "; card #{sample[:card_mib]} MiB" : '')
    $stdout.flush
  rescue StandardError => e
    @failures << "#{e.class}: #{e.message}"
    @samples << {minutes: minutes}
    puts format('%6.1f min  the repeated request failed: %s', minutes, @failures.last)
  end

  # The memory that all programs use on the card, where this can ask for it.
  def card_memory
    return if @card == false # it cannot
    require_relative '../benchmarks/gpu_sensors'
    @card ||= GPUSensors.open
    GPUSensors.read(*@card)[:vram_mib]
  rescue LoadError, StandardError
    @card = false
    nil
  end

  def report
    check('no request failed', @failures.empty?, "#{@turns} turns, #{@failures.size} failed")
    check('every conversation kept its code', @forgotten.empty?, "#{@begun} conversations, #{@forgotten.size} answers without it")
    measured = @samples.select { |s| s[:round_ms] }
    first, last = [measured.first(3), measured.last(3)].map { |samples| samples.map { |s| s[:round_ms] }.sort[samples.size/2] }
    check('the speed at the end is that of the start', first && last <= first*1.05, first && format('%.1f and %.1f ms/round', first, last))
    # The prompt cache fills in the first half. The card's memory is only
    # printed, since other programs use it, too.
    memory = measured.select { |s| s[:process_mib] && s[:minutes] >= @minutes/2.0 }.map { |s| s[:process_mib] }
    check('the memory of the process stays in the second half', memory.last <= [memory.first*1.05, memory.first+256].max, "#{memory.first} and #{memory.last} MiB") if memory.any?
    @failed != true
  end

  def check(name, good, detail)
    puts "#{good ? 'ok  ' : 'FAIL'}  #{name}  (#{detail})"
    @failed = true unless good
  end
end

Soak.main(ARGV) if $PROGRAM_NAME == __FILE__
