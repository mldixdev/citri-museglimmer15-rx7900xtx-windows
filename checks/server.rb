#!/usr/bin/env ruby
# Checks a running server in the ways programs use it: an agent's session with
# tools, a conversation that is cut short and goes on, a long prompt that is
# cancelled, an exact copy and images. It needs only Ruby and takes a few
# minutes. One line for each check; exits with 1 if any fails.
#
#   ruby checks/server.rb [http://127.0.0.1:8080]
#   ruby checks/server.rb [http://127.0.0.1:8080] --context-end
#   check.cmd [...], in the package
#
# The model may word a right answer in another way, so it has three tries. What
# the server has no room or no image encoder for is skipped. --context-end
# fills the context to its last token instead, for a server that was started
# with a small one (--context-size 4096).
require_relative 'chat_server'

class Checks
  ENGINE = File.expand_path('..', __dir__)
  IMAGES = File.join(__dir__, 'images')
  # Something long to read: the engine's own source.
  SOURCES = Dir.glob('lib/**/*.rb', base: ENGINE).sort.map { |file| "=== #{file}\n#{File.read(File.join(ENGINE, file), encoding: 'UTF-8')}\n" }.join
  # And some short files of it to copy.
  COPIED = %w[copy_draft gguf models].map { |name| File.read(File.join(ENGINE, "lib/citri/engine/museglimmer15/rx7900xtx/#{name}.rb"), encoding: 'UTF-8') }
  # The parts, and the context that each needs.
  PARTS = {
    agent: ["an agent's session", 32_768],
    conversation: ['a conversation that is cut and goes on', 24_576],
    cancelled: ['a long prompt that is cancelled', 65_536],
    copy: ['an exact copy', 16_384],
    images: ['images', 16_384],
    settings: ['requests with other settings', 2_048],
    context_end: ["the context's end", 4_096]
  }.freeze
  LIKELIEST = {temperature: 0}.freeze
  TRIES = 3..5 # their seeds

  USAGE = <<~TEXT
    Checks a running server in the ways programs use it, in a few minutes:

      check.cmd [PORT, HOST:PORT or address] [--context-end]

    Without an address, it is http://127.0.0.1:8080. --context-end fills the
    context to its last token instead, for a server with one of 4,096 to 16,384
    tokens. "check.cmd soak" keeps a server busy for an hour, and "check.cmd speed"
    measures it; each has --help.
  TEXT

  # What the command line asks for.
  def self.main(args)
    return puts(USAGE) if (args & %w[-h --help]).any?
    options, addresses = args.partition { |arg| arg.start_with?('--') }
    abort "unknown option: #{(options - ['--context-end']).first}" unless (options - ['--context-end']).empty?
    server = ChatServer.find(addresses.first || 'http://127.0.0.1:8080')
    puts "checking #{server.uri}"
    exit(new(server).run(*(options.empty? ? PARTS.keys-[:context_end] : [:context_end])))
  end

  def self.tool(name, description, required, **parameters)
    properties = parameters.transform_values { |type| type.is_a?(Hash) ? type : {type: type} }
    {type: 'function', function: {name: name, description: description, parameters: {type: 'object', properties: properties, required: required}}}
  end
  TOOLS = [
    tool('read_file', 'Read a text file of the project.', %w[path], path: 'string', offset: 'integer', limit: 'integer'),
    tool('grep', 'Search files with a regular expression.', %w[pattern path], pattern: 'string', path: 'string'),
    tool('edit_file', 'Replace text in a file.', %w[path old_text new_text], path: 'string', old_text: 'string', new_text: 'string'),
    tool('run', 'Run a command.', %w[command], command: 'string', timeout: 'integer'),
    tool('todo', 'Write the list of tasks.', %w[items],
         items: {type: 'array', items: {type: 'object', properties: {text: {type: 'string'}, done: {type: 'boolean'}}}})
  ].freeze

  def initialize(server, out = $stdout)
    @server, @out = server, out
    @count = @failed = 0
  end

  # Runs the parts by name; whether all is well.
  def run(*parts)
    parts.each do |part|
      title, needed = PARTS.fetch(part)
      size = @server.context_size
      if size && size < needed
        @out.puts "skip  #{title}  (it takes a context of #{needed} tokens, and this one has #{size})"
      elsif part == :images && !@server.vision?
        @out.puts "skip  #{title}  (the server was started without them)"
      else
        send(part)
      end
    rescue StandardError => e
      check("the rest of the part '#{title}'", false, "#{e.class}: #{e.message}")
    end
    @out.puts "#{@count-@failed} of #{@count} checks passed"
    @failed.zero?
  end

  private

  def check(name, good, detail = nil)
    @out.puts "#{good ? 'ok  ' : 'FAIL'}  #{name}#{"  (#{detail.to_s.gsub(/\s+/, ' ')[0, 200]})" if detail}"
    @out.flush
    @count += 1
    @failed += 1 unless good
  end

  # Asks, with each try's seed, until a reply is right, and returns that one.
  # The first try is the one that shows what was in the cache.
  def answer(name, right, detail = :text)
    reply = least = nil
    good = TRIES.any? do |seed|
      reply = yield(seed)
      least = [least, reply.cached].compact.min
      right.call(reply)
    end
    check(name, good, detail.is_a?(Proc) ? detail.call(reply) : reply.public_send(detail))
    reply.least = least
    reply
  end

  # Each turn repeats all that came before it.
  def reads_only_new(name, turns, otherwise = nil)
    again = turns.each_cons(2).find { |before, turn| turn.cached.zero? || turn.cached < before.prompt-64 }&.last
    check(name, again.nil?, [(again || turns.last).reused, *(otherwise if again)].join(': '))
  end

  def user(content) = {role: 'user', content: content}
  def result(call, content) = {role: 'tool', tool_call_id: call[:id], content: content}
  def says(*words) = ->(reply) { words.all? { |word| reply.text.include?(word) } }

  # As a coding agent talks: a developer message, tools, no temperature, and
  # the reasoning effort as an argument of the chat template.
  def ask(messages, effort = 'medium', **options)
    @server.chat(messages, tools: TOOLS, reasoning_effort: nil, chat_template_kwargs: {reasoning_effort: effort}, **options)
  end

  def agent
    system = {role: 'developer', content: "You are a coding agent. Use the tools to look at files before you answer. Reference:\n#{SOURCES[0, 24_000]}"}
    main = [system, user('Read VERSION.txt, at the top of the project, with read_file, and tell me which version it gives. It has the sources of that version, too.')]
    opening = nil
    first = answer('a tool call', ->(r) { r.finish == 'tool_calls' && r.called == ['read_file'] && r.arguments[0]['path'].to_s.include?('VERSION') && r.calls[0][:id] },
                   ->(r) { "#{r.finish} #{r.calls}" }) { |seed| ask(main, seed: seed).tap { |reply| opening ||= reply } }
    @reading = opening.timings['prompt_per_second'].to_f # tokens a second
    # Not all of it at the end.
    check('an answer comes in pieces', opening.pieces > 5 && opening.last-opening.first > [opening.timings['predicted_ms'].to_f/2000, 0.05].max,
          format('%d, from %.2f to %.2f s', opening.pieces, opening.first.to_f, opening.last.to_f))
    said = first.reasoning+first.text
    check("the reasoning comes apart and without the format's marks", !first.reasoning.empty? && !said.include?('<|') && !said.include?('atem:'), first.reasoning)
    check('usage and timings', first.written.positive? && first.usage['total_tokens'] == first.prompt+first.written && @reading.positive?, first.speed)
    raise 'without a tool call it does not go on' if first.calls.empty?

    main += [first.message, result(first.calls[0], "version = 4.7.1-rc3\n\nSources of this version:\n\n#{SOURCES[24_000, 46_000]}"), user('[current time: 2026-12-24 13:30]')]
    second = answer("it uses the tool's result", ->(r) { r.finish == 'stop' && r.text.include?('4.7.1') }) { |seed| ask(main, seed: seed) }

    main += [second.message, user('Search the folder lib for "snapshot" and for "rewind", with two calls at once.')]
    third = answer('two calls in one turn', ->(r) { r.finish == 'tool_calls' && r.calls.size >= 2 && r.calls.uniq { |call| call[:id] }.size == r.calls.size }, :calls) { |seed| ask(main, seed: seed) }
    reads_only_new('each turn reads only what is new', [first, second, third])

    answer('arguments with quotes, lines and symbols', ->(r) { r.arguments.dig(0, 'new_text').to_s.include?(%(x < 3 && y > "2":\n)) }, :calls) do |seed|
      ask([system, user('I have read the file already. With edit_file, replace the line `print("hello")` of src/a.py by these two: ' \
                        '`if x < 3 && y > "2":` and `    print("a\\n")`. One call only.')], 'low', seed: seed)
    end
    question = [user('How much is 17 × 23? Only the number.')]
    effort = ->(name) { answer("effort #{name}", ->(r) { r.finish == 'stop' && r.text.include?('391') }, :speed) { |seed| ask(question, name, seed: seed) } }
    effort.call('low')

    # As after a subagent: this is the third conversation.
    main += [third.message, *third.calls.map { |call| result(call, 'lib/cache.rb:12: def rewind') }]
    reads_only_new('back in the first of three conversations it reads only what is new', [third, ask(main)],
                   'the server keeps four conversations unless --cache-sessions or --cache-size says otherwise')
    # As a new session, or a second subagent of the same kind.
    fresh = ask([system, *question])
    check('a new chat reads only what follows the same instructions', fresh.cached > fresh.prompt-64, fresh.reused)
    %w[medium high xhigh].each(&effort)
  end

  def conversation
    source = SOURCES[0, 40_000]
    paths = source.scan(/^=== (\S+)$/).flatten
    talk = [user("#{source}\n\nMy project is called SAPPHIRE-7319 and my dog is called Tobias. Say in 5 lines what this source code does.")]
    turns = [@server.chat(talk)]
    goes_on = lambda do |question, name = nil, right = nil|
      talk += [turns.last.message.except(:reasoning_content), user(question)]
      turns << (name ? answer(name, right) { |seed| @server.chat(talk, seed: seed) } : @server.chat(talk))
    end
    goes_on.call('What is my project called? Only its name.', 'it remembers a name with a number', says('SAPPHIRE-7319'))
    goes_on.call('Write a Python function that adds up the digits of that name, and explain each step in a list.')
    goes_on.call('What is my dog called? One word.', 'it remembers a name', says('Tobias'))
    goes_on.call('Name two files of the source code that I gave you at the start, one on each line, with their whole path.', 'it names files that are there',
                 ->(r) { paths.any? { |path| r.text.include?(path) } })
    reads_only_new('each turn reads only what is new', turns)

    @server.abandon(talk + [turns.last.message.except(:reasoning_content), user('Write a very long story about a lighthouse.')], bytes: 6000)
    after = answer('it goes on after an answer that was cut', says('SAPPHIRE-7319')) { |seed| @server.chat(talk[...-1] + [user('What is my project called? Only its name.')], seed: seed) }
    check('and what was read is still there', after.cached > turns.last.prompt/2, after.reused)

    answer('a tool call in one piece', ->(r) { r.arguments.dig(0, 'path').to_s.include?('notes/plan.txt') }, :calls) do |seed|
      @server.chat([user('Read the file notes/plan.txt with the tool.')], tools: TOOLS, stream: false, stream_options: nil, seed: seed)
    end
    # It counts in the reasoning, too, as with llama.cpp's server.
    said = ->(r) { r.reasoning+r.text }
    answer('a text that stops it', ->(r) { r.finish == 'stop' && said.call(r).include?('12') && !said.call(r).include?('13') }, said) do |seed|
      @server.chat([user('Count from 1 to 20, one number on each line and nothing else.')], stop: ['13'], seed: seed)
    end
  end

  def cancelled
    @reading ||= @server.chat([user("#{SOURCES[-24_000..]}\n\nSay \"hello\".")]).timings['prompt_per_second'].to_f
    # The time that reading a part of a text takes.
    reading = ->(text, part) { @reading.positive? ? text.size / 3.5 / @reading * part : 0 }
    text = SOURCES[0, 150_000]
    long = [user("My number is 4417.\n#{text}\n\nWhich is my number? Only the number.")]
    @server.abandon(long, seconds: reading.call(text, 0.45))
    small = @server.chat([user('Say "hello".')])
    check('a cancelled prompt does not keep the next one waiting', small.first && small.first < 5, format('its first text after %.2f s', small.first.to_f))
    reply = answer('it reads the prompt when it is asked again', says('4417')) { |seed| @server.chat(long, seed: seed) }
    check('what was read of it is kept', reply.cached >= 8192, reply.reused)
    more = SOURCES[150_000, 65_000]
    @server.abandon(long + [reply.message, user("#{more}\n\nSum up the last part in one sentence.")], seconds: reading.call(more, 0.25))
    again = answer('cancelling a new message keeps the conversation', says('4418')) { |seed| @server.chat(long + [reply.message, user('And my number plus one? Only the number.')], seed: seed) }
    # It goes back to a checkpoint, of which there is one every few thousand tokens.
    check('and most of what was read of it', again.cached > reply.prompt/2, again.reused)
  end

  # One in three files: the model itself may slip.
  def copy
    reply = nil
    good = COPIED.any? { |text| copied(reply = @server.chat(copy_request(text), **LIKELIEST)) == text.strip }
    check('it copies a file exactly', good, reply.speed)
  end

  # Agents ask at temperature 0 between two turns of a conversation. Nobody may
  # wait for that, as when the model is loaded into the card again.
  def settings
    _, count, *others = [{}, LIKELIEST, {presence_penalty: 0.5}, {}].map do |options|
      @server.chat([user('Count from 1 to 40, with commas in between and nothing else.')], **options)
    end
    check('temperature 0', count.text.gsub(/\s/, '').include?((1..40).to_a.join(',')), count.text)
    waits = [count, *others].map { |reply| reply.first || Float::INFINITY }
    check('other settings do not make it wait', waits.max < 3, "first text after #{waits.map { |s| s.round(1) }.join(', ')} s")
    # A text that repeats itself, and the same with so large a penalty that no
    # token comes twice among 64.
    plain, penalized = [{}, {presence_penalty: 100}].map do |options|
      @server.complete('one, two, three, '*8, max_tokens: 40, **LIKELIEST, **options).text
    end
    repeats = ->(text) { text.match?(/(.{4,}?)\1\1/m) }
    check('a penalty keeps it from repeating', repeats.call(plain) && !penalized.empty? && !repeats.call(penalized), penalized)
  end

  def copy_request(text) = [user("Copy this file exactly as it is, without a word of yours, in a block of code:\n```ruby\n#{text}\n```")]
  def copied(reply) = reply.text[/```ruby\n(.*?)\n```/m, 1].to_s.strip

  # What is in tables-1280x800.png.
  ROWS = [%w[4471 135.50], %w[4472 98.00], %w[4473 42.00], %w[4474 71.25], %w[4475 116.80], %w[4476 152.00],
          %w[5182 164.40], %w[5183 129.90], %w[5184 57.00], %w[5185 88.30], %w[5186 137.50], %w[5187 64.75]].zip(
            ['Fish tacos x3', 'Mushroom quesadilla x2', 'Hibiscus water 1 l', 'Grilled corn x1', 'Tortilla soup x2', 'Caramel flan x4',
             'Green enchiladas x2', 'Beef stew, large', 'Rice milk 500 ml x3', 'Lentil salad x1', 'Chicken toast x5', 'Doughnuts with jam']).map(&:flatten).freeze

  def image(name) = {type: 'image_url', image_url: {url: "data:image/png;base64,#{[File.binread(File.join(IMAGES, name))].pack('m0')}"}}
  def show(*names, question) = user([*names.map { |name| image(name) }, {type: 'text', text: question}])

  def images
    talk = [show('tables-1280x800.png', 'Write out both tables of the image (one is in 13 px, the other in 11 px): each row with its number, its dish and its price. Only the rows.')]
    items = ROWS.flatten
    missing = ->(r) { items.reject { |item| r.text.downcase.include?(item.downcase) } }
    tables = answer('small print in an image', ->(r) { missing.call(r).size <= 2 },
                    ->(r) { "#{items.size-missing.call(r).size} of #{items.size} items#{", without #{missing.call(r).first(5).join(', ')}" if missing.call(r).any?}, first text after #{r.first.to_f.round(1)} s" }) do |seed|
      @server.chat(talk, seed: seed)
    end
    stew = answer('a second question about it', says('129.90', '5183')) { |seed| @server.chat(talk + [tables.message, user('What does the beef stew cost, and which number does it have? Only those two.')], seed: seed) }
    reads_only_new('which does not read the image again', [tables, stew])
    answer('a screenshot of code', ->(r) { says('test_payment_48', '1444.96', '6503.96').call(r) && r.text.match?(/(?<![\d.,])6(?![\d.,]*\d)/) }) do |seed|
      @server.chat([show('code-1920x1080.png', 'Which test failed in the terminal, and which two numbers does it compare? On which line of the editor is the factor computed?')], seed: seed)
    end
    answer('two images in one message', ->(r) { %w[7b red monthly_payment].all? { |item| r.text.downcase.include?(item) } }) do |seed|
      @server.chat([show('shapes-640x480.png', 'code-1920x1080.png', 'First image: which text does it have, and which colour is the circle? Second image: what is the function called?')], seed: seed)
    end
  end

  def context_end
    size = @server.context_size
    raise "the context has #{size || 'an unknown number of'} tokens: start the server with --context-size 4096" if size.nil? || size > 16_384
    full = ->(reply) { reply.finish == 'length' && reply.usage['total_tokens'] == size }
    filled = ->(reply) { "#{reply.finish}, #{reply.usage['total_tokens']} of #{size}, #{reply.speed}" }
    ["one, two, three, four, five, six, seven, eight, nine, ten, eleven, twelve.\n", "def add(a, b)\n  a + b\nend\n\nputs add(2, 3)\n"].each do |line|
      [12, 13].each do |times|
        reply = @server.complete(line*times, **LIKELIEST)
        check('text that repeats fills the context', full.call(reply), filled.call(reply))
      end
    end
    # Two thirds of the context, and then the same again.
    answer('a copy for which there is no room', full, filled) do |seed|
      @server.chat(copy_request(SOURCES[0, size*12/5]), max_completion_tokens: nil, seed: seed, **LIKELIEST)
    end
    text = COPIED[0][0, 2000]
    [1, 2, 7, 15, 16, 17, 33].each do |n|
      reply = @server.chat(copy_request(text), max_completion_tokens: 300+n, **LIKELIEST)
      check("a limit of #{300+n} tokens", reply.finish == 'length' && reply.written == 300+n, "#{reply.finish}, #{reply.written}")
    end
    check('it copies a file exactly', copied(@server.chat(copy_request(text), **LIKELIEST)) == text.strip)
    penalties = @server.chat(copy_request(text), repeat_penalty: 1.05, presence_penalty: 0.3)
    check('penalties', %w[stop length].include?(penalties.finish) && penalties.written.positive?, penalties.speed)
    mark = text.lines[12][0, 24]
    stopped = @server.chat(copy_request(text), stop: [mark], **LIKELIEST)
    check('a text that stops it in the middle of a copy', stopped.finish == 'stop' && !stopped.text.include?(mark) && stopped.text.size > 100, stopped.text[-60..])
    answer('it answers as before', says('42')) { |seed| @server.chat([user('How much is 17 + 25? Only the number.')], seed: seed) }
  end
end

Checks.main(ARGV) if $PROGRAM_NAME == __FILE__
