#!/usr/bin/env ruby
# Checks a running server in the ways programs use it: an agent's session with
# tools, a conversation that is cut short and goes on, a long prompt that is
# cancelled, an exact copy and images. It needs only Ruby and takes a few
# minutes. One line for each check; exits with 1 if any fails.
#
#   ruby checks/server.rb [http://127.0.0.1:8080] [--no-images]
#   ruby checks/server.rb [http://127.0.0.1:8080] --context-end
#
# --context-end fills the context to its last token instead, for a server that
# was started with a small one (--context-size 4096).
require 'json'
require 'net/http'
require 'socket'
require 'uri'

# A server with OpenAI's chat API.
class ChatServer
  # finish: why it stopped. first: the seconds until its first text.
  Reply = Struct.new(:text, :reasoning, :calls, :finish, :usage, :timings, :pieces, :first, keyword_init: true) do
    def prompt = usage['prompt_tokens'].to_i
    def cached = usage.dig('prompt_tokens_details', 'cached_tokens').to_i
    def written = usage['completion_tokens'].to_i
    def speed = format('%d tokens at %.0f/s', written, timings['predicted_per_second'].to_f)
    def reused = "#{cached} of #{prompt} tokens were in the cache"

    def called = calls.map { |call| call[:function][:name] }
    def arguments = calls.map { |call| JSON.parse(call[:function][:arguments]) }
    # As the next request gives it back.
    def message = {role: 'assistant', content: text, reasoning_content: reasoning, tool_calls: (calls if calls.any?)}.compact
  end

  def initialize(url)
    @uri = URI(url)
  end

  def context_size
    JSON.parse(Net::HTTP.get(@uri.host, '/props', @uri.port)).dig('default_generation_settings', 'n_ctx').to_i
  end

  # The seed makes a second run write the same.
  def chat(messages, **options)
    post('/v1/chat/completions', messages: messages, reasoning_effort: 'low', max_completion_tokens: 4000, seed: 3, **options)
  end

  def complete(prompt, **options) = post('/v1/completions', prompt: prompt, **options)

  # Sends a chat request and goes away without a word, as a program that is
  # closed: after some seconds, or once it has received some bytes.
  def abandon(messages, seconds: 0, bytes: 0)
    body = JSON.generate(model: 'default', messages: messages, stream: true, reasoning_effort: 'low', max_completion_tokens: 2000)
    socket = TCPSocket.new(@uri.host, @uri.port)
    socket.write("POST /v1/chat/completions HTTP/1.1\r\nHost: #{@uri.host}\r\nConnection: close\r\nContent-Type: application/json\r\n" \
                 "Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    sleep seconds
    bytes -= socket.readpartial(4096).bytesize while bytes.positive?
    socket.setsockopt(Socket::Option.linger(true, 0))
  ensure
    socket&.close
  end

  private

  def post(path, **body)
    request = Net::HTTP::Post.new(path, 'content-type' => 'application/json')
    request.body = JSON.generate({model: 'default', stream: true, stream_options: {include_usage: true}}.merge(body))
    reply = Reply.new(text: +'', reasoning: +'', calls: [], usage: {}, timings: {}, pieces: 0)
    started = clock
    Net::HTTP.start(@uri.host, @uri.port, read_timeout: 600) do |http|
      http.request(request) do |response|
        rest = +''
        response.read_body do |chunk|
          rest << chunk
          while (line = rest.slice!(/\A[^\n]*\n/))
            add(reply, JSON.parse(line.delete_prefix('data: ')), started) if line.start_with?('data: {')
          end
        end
        add(reply, JSON.parse(rest), started) if rest.start_with?('{') # not in pieces
        raise "it answers #{response.code}" unless response.is_a?(Net::HTTPSuccess)
      end
    end
    reply
  end

  def add(reply, event, started)
    raise "it answers: #{event.dig('error', 'message')}" if event['error']
    reply.usage = event['usage'] || reply.usage
    reply.timings = event['timings'] || reply.timings
    choice = event.dig('choices', 0) or return
    reply.finish = choice['finish_reason'] || reply.finish
    delta = choice['delta'] || choice['message'] || {'content' => choice['text']}
    text, reasoning = delta.values_at('content', 'reasoning_content').map(&:to_s)
    unless text.empty? && reasoning.empty?
      reply.first ||= clock-started
      reply.pieces += 1
    end
    reply.text << text
    reply.reasoning << reasoning
    Array(delta['tool_calls']).each_with_index do |part, i|
      call = reply.calls[part['index'] || i] ||= {id: part['id'], type: 'function', function: {name: +'', arguments: +''}}
      %w[name arguments].each { |key| call[:function][key.to_sym] << part.dig('function', key).to_s }
    end
  end

  def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

class Checks
  ENGINE = File.expand_path('..', __dir__)
  IMAGES = File.join(__dir__, 'images')
  # Something long to read: the engine's own source.
  SOURCES = Dir[File.join(ENGINE, 'lib/**/*.rb')].sort.map do |file|
    "=== #{file.delete_prefix("#{ENGINE}/")}\n#{File.read(file, encoding: 'UTF-8')}\n"
  end.join
  # Only the likeliest token, without the time that another temperature costs.
  LIKELIEST = {min_p: 1.0}.freeze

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

  def initialize(server)
    @server = server
    @count = @failed = 0
  end

  # Runs the parts by name; whether all is well.
  def run(*parts)
    parts.each do |part|
      send(part)
    rescue StandardError => e
      check("the rest of the part '#{part}'", false, "#{e.class}: #{e.message}")
    end
    puts "#{@count-@failed} of #{@count} checks passed"
    @failed.zero?
  end

  private

  def check(name, good, detail = nil)
    puts "#{good ? 'ok  ' : 'FAIL'}  #{name}#{"  (#{detail.to_s.gsub(/\s+/, ' ')[0, 200]})" if detail}"
    $stdout.flush
    @count += 1
    @failed += 1 unless good
  end

  def user(content) = {role: 'user', content: content}
  def result(call, content) = {role: 'tool', tool_call_id: call[:id], content: content}

  # As a coding agent talks: a developer message, tools, no temperature, and
  # the reasoning effort as an argument of the chat template.
  def ask(messages, effort = 'medium', **options)
    @server.chat(messages, tools: TOOLS, reasoning_effort: nil, chat_template_kwargs: {reasoning_effort: effort}, **options)
  end

  def agent
    system = {role: 'developer', content: "You are a coding agent. Use the tools to look at files before you answer. Reference:\n#{SOURCES[0, 24_000]}"}
    main = [system, user('Read VERSION.txt, at the top of the project, with read_file, and tell me which version it gives. It has the sources of that version, too.')]
    first = ask(main)
    @reading = first.timings['prompt_per_second'].to_f
    check('an answer comes in pieces', first.pieces > 5, format('%d, the first after %.2f s', first.pieces, first.first.to_f))
    check('a tool call', first.finish == 'tool_calls' && first.called == ['read_file'] && first.arguments[0]['path'].to_s.include?('VERSION') && first.calls[0][:id],
          "#{first.finish} #{first.calls}")
    said = first.reasoning+first.text
    check("the reasoning comes apart and without the format's marks", !first.reasoning.empty? && !said.include?('<|') && !said.include?('atem:'), first.reasoning)
    check('usage and timings', first.written.positive? && first.usage['total_tokens'] == first.prompt+first.written && @reading.positive?, first.speed)
    raise 'without a tool call it does not go on' if first.calls.empty?

    main += [first.message, result(first.calls[0], "version = 4.7.1-rc3\n\nSources of this version:\n\n#{SOURCES[24_000, 46_000]}"), user('[current time: 2026-12-24 13:30]')]
    second = ask(main)
    check("it uses the tool's result", second.finish == 'stop' && second.text.include?('4.7.1'), second.text)
    check('the second turn reads only what is new', second.cached >= first.prompt-64, second.reused)

    main += [second.message, user('Search the folder lib for "snapshot" and for "rewind", with two calls at once.')]
    third = ask(main)
    check('two calls in one turn', third.finish == 'tool_calls' && third.calls.size >= 2 && third.calls.uniq { |call| call[:id] }.size == third.calls.size, third.calls)
    check('the third turn reads only what is new', third.cached >= second.prompt-64, third.reused)

    edit = ask([system, user('I have read the file already. With edit_file, replace the line `print("hello")` of src/a.py by these two: ' \
                             '`if x < 3 && y > "2":` and `    print("a\\n")`. One call only.')], 'low')
    check('arguments with quotes, lines and symbols', edit.arguments.dig(0, 'new_text').to_s.include?(%(x < 3 && y > "2":\n)), edit.calls)
    question = [user('How much is 17 × 23? Only the number.')]
    answer = ->(effort) { ask(question, effort).then { |r| check("effort #{effort}", r.finish == 'stop' && r.text.include?('391'), r.speed) } }
    answer.call('low')

    # As after a subagent. The server keeps four conversations unless it was
    # told otherwise, and this is the third.
    main += [third.message, *third.calls.map { |call| result(call, 'lib/cache.rb:12: def rewind') }]
    back = ask(main)
    check('back in the main conversation it reads only what is new', back.cached >= third.prompt-64, back.reused)
    %w[medium high xhigh].each(&answer)
  end

  def conversation
    source = SOURCES[0, 40_000]
    paths = source.scan(/^=== (\S+)$/).flatten
    talk = [user("#{source}\n\nMy project is called SAPPHIRE-7319 and my dog is called Tobias. Say in 5 lines what this source code does.")]
    replies = ['What is my project called? Only its name.', 'Write a Python function that adds up the digits of that name, and explain each step in a list.',
               'What is my dog called? One word.', 'Name two files of the source code that I gave you at the start, one on each line, with their whole path.', nil].map do |question|
      reply = @server.chat(talk)
      talk += [reply.message.except(:reasoning_content), user(question)] if question
      reply
    end
    _, project, function, dog, files = replies
    check('it remembers a name with a number', project.text.include?('SAPPHIRE-7319'), project.text)
    check('it remembers a name', dog.text.include?('Tobias'), dog.text)
    check('it names files that are there', files.text.lines.any? { |line| paths.include?(line.delete('`*').strip.delete_prefix('- ')) }, files.text)
    check('each turn reads only what is new', [project, function, dog, files].all? { |r| r.cached > r.prompt*0.9 }, files.reused)

    @server.abandon(talk + [files.message.except(:reasoning_content), user('Write a very long story about a lighthouse.')], bytes: 6000)
    after = @server.chat(talk[...-1] + [user('What is my project called? Only its name.')])
    check('it goes on after an answer that was cut', after.text.include?('SAPPHIRE-7319') && after.cached.positive?, "#{after.text}; #{after.reused}")

    whole = @server.chat([user('Read the file notes/plan.txt with the tool.')], tools: TOOLS, stream: false, stream_options: nil)
    check('a tool call in one piece', whole.arguments.dig(0, 'path').to_s.include?('notes/plan.txt'), whole.calls)
    # It counts in the reasoning, too, as with llama.cpp's server.
    stopped = @server.chat([user('Count from 1 to 20, one number on each line and nothing else.')], stop: ['13'])
    check('a text that stops it', stopped.finish == 'stop' && stopped.text.include?('12') && !stopped.text.include?('13'), stopped.text)
  end

  def cancelled
    # The time that reading a part of a text takes.
    reading = ->(text, part) { @reading.to_f.positive? ? text.size / 3.5 / @reading * part : 0 }
    text = SOURCES[0, 150_000]
    long = [user("My number is 4417.\n#{text}\n\nWhich is my number? Only the number.")]
    @server.abandon(long, seconds: reading.call(text, 0.45))
    small = @server.chat([user('Say "hello".')])
    check('a cancelled prompt does not keep the next one waiting', small.first && small.first < 5, format('its first text after %.2f s', small.first.to_f))
    reply = @server.chat(long)
    check('what was read of it is kept', reply.cached >= 8192 && reply.text.include?('4417'), "#{reply.text}; #{reply.reused}")
    more = SOURCES[150_000, 65_000]
    @server.abandon(long + [reply.message, user("#{more}\n\nSum up the last part in one sentence.")], seconds: reading.call(more, 0.25))
    again = @server.chat(long + [reply.message, user('And my number plus one? Only the number.')])
    check('cancelling a new message keeps the conversation', again.cached > reply.prompt-600 && again.text.include?('4418'), "#{again.text}; #{again.reused}")
  end

  def copy
    file = File.join(ENGINE, 'lib/citri/engine/museglimmer15/rx7900xtx/copy_draft.rb')
    text = File.read(file, encoding: 'UTF-8')
    reply = @server.chat(copy_request(text), **LIKELIEST)
    check('it copies a file exactly', copied(reply) == text.strip, reply.speed)
  end

  # The last part: for it, the engine builds its graphs anew.
  def temperature_zero
    count = @server.chat([user('Count from 1 to 40, with commas in between and nothing else.')], temperature: 0)
    check('temperature 0', count.text.delete(' ').include?((1..40).to_a.join(',')), count.text)
  end

  def copy_request(text, more = '') = [user("Copy this file exactly as it is, without a word of yours, in a block of code:\n```ruby\n#{text}\n```#{more}")]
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
    tables = @server.chat(talk)
    read = ROWS.flatten.count { |item| tables.text.include?(item) }
    check('small print in an image', read == ROWS.flatten.size, format('%d of %d items, first text after %.1f s', read, ROWS.flatten.size, tables.first.to_f))
    stew = @server.chat(talk + [tables.message, user('What does the beef stew cost, and which number does it have? Only those two.')])
    check('a second question does not read the image again', stew.text.include?('129.90') && stew.text.include?('5183') && stew.cached > tables.prompt/2, "#{stew.text}; #{stew.reused}")
    code = @server.chat([show('code-1920x1080.png', 'Which test failed in the terminal, and which two numbers does it compare? On which line of the editor is the factor computed?')])
    check('a screenshot of code', %w[test_payment_48 1444.96 6503.96 6].all? { |item| code.text.include?(item) }, code.text)
    two = @server.chat([show('shapes-640x480.png', 'code-1920x1080.png', 'First image: which text does it have, and which colour is the circle? Second image: what is the function called?')])
    check('two images in one message', %w[7b red monthly_payment].all? { |item| two.text.downcase.include?(item) }, two.text)
  end

  def context_end
    size = @server.context_size
    raise "the context has #{size} tokens: start the server with --context-size 4096" if size > 16_384
    ["one, two, three, four, five, six, seven, eight, nine, ten, eleven, twelve.\n", "def add(a, b)\n  a + b\nend\n\nputs add(2, 3)\n"].each do |line|
      [12, 13].each do |times|
        reply = @server.complete(line*times, **LIKELIEST)
        check('text that repeats fills the context', reply.finish == 'length' && reply.usage['total_tokens'] == size, "#{reply.usage['total_tokens']} of #{size}, #{reply.speed}")
      end
    end
    text = File.read(File.join(ENGINE, 'lib/citri/engine/museglimmer15/rx7900xtx/copy_draft.rb'), encoding: 'UTF-8')[0, 2000]
    endless = @server.chat(copy_request(text, "\nWhen you have finished, copy it again, and again, without ever stopping, 200 times at least."), max_completion_tokens: nil, **LIKELIEST)
    check('an answer without an end', (endless.finish == 'length' && endless.usage['total_tokens'] == size) || endless.finish == 'stop', "#{endless.finish}, #{endless.speed}")
    [1, 2, 7, 15, 16, 17, 33].each do |n|
      reply = @server.chat(copy_request(text), max_completion_tokens: 300+n, **LIKELIEST)
      check("a limit of #{300+n} tokens", (reply.finish == 'length' && reply.written == 300+n) || (reply.finish == 'stop' && reply.written < 300+n), "#{reply.finish}, #{reply.written}")
    end
    check('it copies a file exactly', copied(@server.chat(copy_request(text), **LIKELIEST)) == text.strip)
    penalties = @server.chat(copy_request(text), repeat_penalty: 1.05, presence_penalty: 0.3)
    check('penalties', %w[stop length].include?(penalties.finish) && penalties.written.positive?, penalties.speed)
    mark = text.lines[12][0, 24]
    stopped = @server.chat(copy_request(text), stop: [mark], **LIKELIEST)
    check('a text that stops it in the middle of a copy', stopped.finish == 'stop' && !stopped.text.include?(mark) && stopped.text.size > 100, stopped.text[-60..])
    check('it answers as before', @server.chat([user('How much is 17 + 25? Only the number.')]).text.include?('42'))
  end
end

options, urls = ARGV.partition { |arg| arg.start_with?('--') }
abort "unknown option: #{(options - %w[--no-images --context-end]).first}" unless (options - %w[--no-images --context-end]).empty?
server = ChatServer.new(urls.first || 'http://127.0.0.1:8080')
begin
  server.context_size
rescue SystemCallError, SocketError, EOFError => e
  abort "no server at #{urls.first || 'http://127.0.0.1:8080'}: #{e.message}"
rescue JSON::ParserError
  nil # another server, perhaps
end
parts = options.include?('--context-end') ? %i[context_end] : %i[agent conversation cancelled copy images temperature_zero]
parts.delete(:images) if options.include?('--no-images')
exit(Checks.new(server).run(*parts))
