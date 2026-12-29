require 'json'
require 'socket'

# A server whose model knows the answers to the questions of checks/server.rb,
# and that behaves as the real one: four letters are a token, one request at a
# time, and it keeps what it read, also of a request that was cancelled. A test
# can change an answer.
class PretendServer
  READS = 100_000 # tokens a second
  STEP = 2048     # it looks whether the client is still there
  THOUGHT = 'I know the answer to this one.'.split(/(?= )/).freeze
  Kept = Struct.new(:text, :points)
  ROWS = ['4471 Fish tacos x3 135.50', '4472 Mushroom quesadilla x2 98.00', '4473 Hibiscus water 1 l 42.00', '4474 Grilled corn x1 71.25',
          '4475 Tortilla soup x2 116.80', '4476 Caramel flan x4 152.00', '5182 Green enchiladas x2 164.40', '5183 Beef stew, large 129.90',
          '5184 Rice milk 500 ml x3 57.00', '5185 Lentil salad x1 88.30', '5186 Chicken toast x5 137.50', '5187 Doughnuts with jam 64.75'].join("\n")
  ANSWERS = [
    [/Read VERSION.txt/, [['read_file', {path: 'VERSION.txt'}]]],
    [/current time/, 'It gives version 4.7.1-rc3.'],
    [/Search the folder lib/, [['grep', {pattern: 'snapshot', path: 'lib'}], ['grep', {pattern: 'rewind', path: 'lib'}]]],
    [/I have read the file already/, [['edit_file', {path: 'src/a.py', old_text: 'print("hello")', new_text: %(if x < 3 && y > "2":\n    print("a\\n"))}]]],
    [/17 × 23/, '391'], [/17 \+ 25/, '42'], [/Say "hello"/, 'hello'],
    [/Say in 5 lines/, 'It runs a model.'], [/my project called/, 'SAPPHIRE-7319'], [/my dog called/, 'Tobias'],
    [/adds up the digits/, 'def add(name): ...'], [/Name two files/, ->(all) { all.scan(/^=== (\S+)/).flatten.first(2).join("\n") }],
    [/story about a lighthouse/, 'It was dark. '*2000],
    [/notes\/plan.txt/, [['read_file', {path: 'notes/plan.txt'}]]],
    [/from 1 to 20,/, (1..20).to_a.join("\n")], [/from 1 to 40,/, (1..40).to_a.join(', ')],
    [/number plus one/, '4418'], [/Which is my number/, '4417'], [/Sum up/, 'More of the same.'],
    [/Copy this file/, ->(all) { "```ruby\n#{all[/```ruby\n(.*?)\n```/m, 1]}\n```" }],
    [/Write out both tables/, ROWS], [/beef stew cost/, '129.90, 5183'],
    [/Which test failed/, 'test_payment_48: 1444.96 != 6503.96. The factor is computed on line 6.'],
    [/First image/, 'GATE 7B, in a red circle. monthly_payment.']
  ].freeze

  attr_reader :address

  # keeps: how many conversations. instructions: whether a new one goes on from
  # the system message of another.
  def initialize(context: 262_144, vision: true, keeps: 4, instructions: true, props: {default_generation_settings: {n_ctx: context}, modalities: {vision: vision}})
    @context, @keeps, @instructions, @props = context, keeps, instructions, JSON.generate(props)
    @kept, @changes, @lock = [], [], Mutex.new
    @server = TCPServer.new('127.0.0.1', 0)
    @address = "http://127.0.0.1:#{@server.addr[1]}"
    @thread = Thread.new { loop { Thread.new(@server.accept) { |client| serve(client) } } }
  end

  def stop
    @thread.kill
    @server.close
  end

  # What it answers to a question instead: the block gets the answer, a Hash
  # with :text, :calls, :finish and the seconds that it waits :before all and
  # at each piece (:wait), and how many times it was asked.
  def change(question, &block) = @changes << [question, 0, block]

  private

  Gone = Class.new(StandardError)

  def serve(client)
    path = client.gets.to_s.split[1]
    size = 0
    while (line = client.gets.to_s.strip) != ''
      size = line[/\Acontent-length: (\d+)/i, 1].to_i.nonzero? || size
    end
    request = JSON.parse(client.read(size), symbolize_names: true) if size.positive?
    if path == '/props'
      client.write("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n#{@props}")
    else
      @lock.synchronize { answer(client, request) }
    end
  rescue Gone, SystemCallError, IOError
    # as a client that was closed
  ensure
    client.close
  end

  def answer(client, request)
    text, question = prompt(request)
    cached = read(client, text)
    room = [request[:max_completion_tokens], @context-text.size/4].compact.min
    reply = reply_to(question, text, request, room)
    began = clock
    pieces = reply[:text].empty? ? [] : reply[:text].chars.each_slice([reply[:text].size/8, 4].max).map(&:join)
    client.write("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
    pieces = [pieces.join] if request[:stream] == false
    events = [*THOUGHT.map { |word| {reasoning_content: word} }, *pieces.map { |piece| {content: piece} }]
    events += reply[:calls].each_with_index.map { |(name, arguments), i| {tool_calls: [{index: i, id: "call_#{i}", type: 'function', function: {name: name, arguments: JSON.generate(arguments)}}]} }
    sleep reply[:before]
    unless request[:stream] == false
      events.each do |delta|
        sleep reply[:wait]
        still_there(client)
        client.write("data: #{JSON.generate(choices: [request[:prompt] ? {text: delta[:content]} : {delta: delta}])}\n\n")
      end
    end
    written = [reply[:text].size.fdiv(4).ceil, 1].max
    done = {choices: [{finish_reason: reply[:finish]}], usage: {prompt_tokens: text.size/4, completion_tokens: written, total_tokens: text.size/4+written, prompt_tokens_details: {cached_tokens: cached}},
            timings: {prompt_per_second: READS, predicted_per_second: 100.0, predicted_ms: 1000*(clock-began)}}
    if request[:stream] == false
      done[:choices][0][:message] = {content: reply[:text], reasoning_content: THOUGHT.join, tool_calls: reply[:calls].map { |name, arguments| {id: 'call_0', type: 'function', function: {name: name, arguments: JSON.generate(arguments)}} }}
      client.write(JSON.generate(done))
    else
      client.write("data: #{JSON.generate(done)}\n\ndata: [DONE]\n\n")
    end
  end

  # What the model reads, and the last question of the user.
  def prompt(request)
    return [request[:prompt], request[:prompt]] if request[:prompt]
    messages = request[:messages].map do |message|
      content = message[:content]
      content = content.map { |part| part[:text] || part.dig(:image_url, :url)[-4000..] }.join if content.is_a?(Array)
      "<#{message[:role]}>#{content}#{JSON.generate(message[:tool_calls]) if message[:tool_calls]}"
    end
    last = messages.last
    ["#{JSON.generate(request[:tools])}#{messages.join}<assistant>", last.start_with?('<user>') ? "#{last[0, 200]}\n#{last[-400..]}" : '']
  end

  # Reads what it has not read yet, and returns how many tokens it had: the
  # last checkpoint before the first letter that differs.
  def read(client, text)
    bytes = text.b
    before, cached = @kept.map { |kept| [kept, kept.points.select { |point| point*4 <= same(kept.text, bytes) }.max] }.max_by(&:last)
    done = cached ||= 0
    system = bytes.index('<user>').to_i/4
    until done == text.size/4
      still_there(client)
      step = [STEP, text.size/4-done].min
      sleep step.fdiv(READS)
      done += step
    end
    cached
  ensure
    @kept.delete(before) if cached > system # else it is another conversation's, too
    points = [*(0..done).step(8192), (done if done == text.size/4), (system if @instructions && system <= done)].compact
    @kept = [*@kept, Kept.new(bytes, points)].last(@keeps)
  end

  # How much of the start is the same.
  def same(one, other)
    most = [one.size, other.size].min
    (0..most).bsearch { |n| n == most || one[0..n] != other[0..n] }
  end

  def still_there(client)
    raise Gone if client.read_nonblock(1, exception: false).nil?
  end

  def reply_to(question, all, request, room)
    found = request[:prompt] ? request[:prompt]*400 : ANSWERS.find { |pattern, _| question.match?(pattern) }&.last || 'All right.'
    found = found.call(all) if found.is_a?(Proc)
    reply = {text: found.is_a?(Array) ? +'' : found.dup, calls: found.is_a?(Array) ? found : [], finish: found.is_a?(Array) ? 'tool_calls' : 'stop', before: 0, wait: 0}
    reply[:wait] = 0.03 if question.include?('VERSION.txt')
    Array(request[:stop]).each { |stop| reply[:text] = reply[:text].split(stop, 2).first }
    reply.update(text: reply[:text][0, room*4], finish: 'length') if reply[:text].size > room*4
    reply[:text] = +'No word comes again.' if request[:presence_penalty].to_f >= 100
    @changes.each { |change| change[2].call(reply, change[1] += 1) if question.match?(change[0]) }
    reply
  end

  def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
