require 'minitest/autorun'
require 'minitest/mock'
require 'stringio'
require 'rack/mock_request'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

class MuseChatTest < Minitest::Test
  WEATHER = {'type'=>'function', 'function'=>{'name'=>'get_weather', 'description'=>'Weather now',
             'parameters'=>{'type'=>'object', 'properties'=>{'city'=>{'type'=>'string'}, 'days'=>{'type'=>'integer'}}, 'required'=>['city']}}}.freeze

  def unmarked(text) = text.b.delete(Citri::Engine::MuseGlimmer15::RX7900XTX::Chat::OPEN).delete(Citri::Engine::MuseGlimmer15::RX7900XTX::Chat::CLOSE).force_encoding('UTF-8')

  # test/fixtures/muse_chat_tools.txt is the GGUF chat template's rendering
  # (jinja2, add_generation_prompt, tojson as json.dumps) with @DATE@ for
  # the current date.
  def test_prompt_matches_the_template
    call = {'id'=>'c1', 'type'=>'function',
            'function'=>{'name'=>'get_weather', 'arguments'=>'{"city":"Paris","days":2,"opts":{"a":[1,true,null]}}'}}
    messages = [{'role'=>'system', 'content'=>'Be terse.'},
                {'role'=>'user', 'content'=>'Weather in <|Paris|>?'},
                {'role'=>'assistant', 'reasoning_content'=>'Call it.', 'content'=>'Checking.', 'tool_calls'=>[call]},
                {'role'=>'tool', 'tool_call_id'=>'c1', 'content'=>'rain'},
                {'role'=>'assistant', 'content'=>'Rain.'},
                {'role'=>'user', 'content'=>'Thanks'}]
    expected = File.read(File.expand_path('fixtures/muse_chat_tools.txt', __dir__)).sub('@DATE@', Time.now.strftime('%Y-%m-%d'))
    assert_equal expected, unmarked(Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new(messages, [WEATHER], 'auto', reasoning: 'low').prompt)
  end

  def test_reasoning_effort_in_instructions_becomes_strength
    prompt = unmarked(Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'system', 'content'=>'Reasoning effort: 3.'}, {'role'=>'user', 'content'=>'Hi'}],
                                           [], 'auto', reasoning: 'high').prompt)
    assert_includes prompt, "\n\nReasoning strength: 3.\n\n"
    refute_includes prompt, 'Reasoning strength: 256.'
    assert_raises(ArgumentError) { Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'user', 'content'=>'Hi'}], [], 'auto', reasoning: 'off') }
  end

  # An image part becomes the image's embeddings between <|image_start|> and
  # <|image_end|> (llama.cpp's mtmd); the server expands the <|patch|>.
  def test_image_parts_mark_their_images
    url = 'data:image/png;base64,' + ['PNG'].pack('m0')
    chat = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'user', 'content'=>[{'type'=>'text', 'text'=>'See <|patch|>'},
                                                             {'type'=>'image_url', 'image_url'=>{'url'=>url}}]}], [], 'auto', reasoning: 'low')
    assert unmarked(chat.prompt).end_with?('<|start|>user<|message|>See < |patch|><|image_start|><|patch|><|image_end|><|eot|><|start|>assistant')
    assert_equal ['PNG'], chat.images
  end

  def test_parse_call
    chat = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'user', 'content'=>'Hi'}], [WEATHER], 'auto', reasoning: 'low')
    call = chat.parse_call(%(<atem:function_calls>\n<atem:invoke name="get_weather">\n<atem:parameter name="city">New & York</atem:parameter>\n) +
                           %(<atem:parameter name="days">3</atem:parameter>\n</atem:invoke>\n</atem:function_calls>))
    assert_equal 'get_weather', call.dig(:function, :name)
    assert_equal({'city'=>'New & York', 'days'=>3}, JSON.parse(call.dig(:function, :arguments)))
    assert_nil chat.parse_call(%(<atem:function_calls>\n<atem:invoke name="other">\n</atem:invoke>\n</atem:function_calls>))
    assert_nil chat.parse_call('not a call')
  end

  def invoke(name = 'get_weather', city = 'Paris')
    %(<atem:invoke name="#{name}">\n<atem:parameter name="city">#{city}</atem:parameter>\n</atem:invoke>)
  end

  def block(*invokes) = "<atem:function_calls>\n#{invokes.join("\n")}\n</atem:function_calls>"

  # Calls that parse_call refuses, from unimo-chan's #2.
  def test_parse_calls_tolerates_other_formats
    chat = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'user', 'content'=>'Hi'}], [WEATHER], 'auto', reasoning: 'low')
    cities = ->(text) { calls, around = chat.parse_calls(text); [calls&.map { |c| JSON.parse(c.dig(:function, :arguments))['city'] }, around] }
    {"Let me look.\n#{block(invoke)}\nDone." => [['Paris'], "Let me look.\n\nDone."],
     block(invoke, invoke('get_weather', 'Rome')) => [%w[Paris Rome], ''],
     block(invoke('functions.get_weather')) => [['Paris'], ''],
     block(invoke).gsub('</atem:', '</atem: ') => [['Paris'], ''],
     block(invoke).tr('"', "'") => [['Paris'], ''],
     # A value may show the format itself.
     block(invoke('get_weather', '<atem:invoke name="x">')) => [['<atem:invoke name="x">'], '']}.each do |text, expected|
      assert_nil chat.parse_call(text) unless expected.first == ['<atem:invoke name="x">']
      assert_equal expected, cities.(text), text
    end
    # Incomplete or unknown calls leave the whole message as text.
    whole = block(invoke, invoke('get_weather', 'Rome'))
    (1...whole.index('</atem:invoke>', whole.index('Rome'))).each do |n|
      cut = whole[0, n]
      calls, around = chat.parse_calls(cut)
      # Only a cut right after the first call leaves a complete message.
      assert_equal cut.match?(%r{</atem:invoke>\s*\z}) ? [1, ''] : [nil, nil], [calls&.size, around], cut
    end
    [block(invoke, invoke('other')), block(invoke, '<atem:invoke name="get_weather">junk</atem:invoke>'),
     block(invoke, '<atem:invoke>'), 'not a call'].each { |text| assert_nil chat.parse_calls(text), text }
  end

  # The header of a call names its function, too: when only the namespace
  # differs, or the call has no name, it is that one.
  def test_the_recipient_names_the_function
    chat = ->(name, **options) { Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'user', 'content'=>'Hi'}], [{'type'=>'function', 'function'=>WEATHER['function'].merge('name'=>name)}], 'auto', reasoning: 'low', **options) }
    name = ->(call) { call&.dig(:function, :name) }
    weather = chat.call('get_weather')
    %w[get_weather.get_weather functions.get_weather].each do |written|
      assert_equal 'get_weather', name.call(weather.parse_call(block(invoke(written)), 'get_weather'))
      assert_nil weather.parse_call(block(invoke(written)))
    end
    assert_equal 'functions.get_weather', name.call(chat.call('functions.get_weather').parse_call(block(invoke('get_weather')), 'functions.get_weather'))
    nameless = block(invoke.sub(' name="get_weather"', ''))
    assert_equal 'get_weather', name.call(weather.parse_calls(nameless, 'get_weather')&.first&.first)
    # It names the first call only.
    assert_nil weather.parse_calls(block(invoke, invoke.sub(' name="get_weather"', '')), 'get_weather')
    # Never one of another name.
    [['get_weather.other', 'get_weather'], ['other', 'get_weather'], ['other.other', 'other']].each do |written, recipient|
      assert_nil weather.parse_call(block(invoke(written)), recipient)
      assert_nil weather.parse_calls(block(invoke(written)), recipient)
    end
    [nil, 'other'].each { |recipient| assert_nil weather.parse_calls(nameless, recipient) }
    # The same of functions that are not among the tools, if the namespace is
    # the name again: any other may be one of its own.
    any = chat.call('github.search', undeclared: true)
    [['shell.shell', 'shell', 'shell'], ['web.shell', 'web.shell', 'web.shell'], ['web.shell', 'shell', 'web.shell'], ['web.open', 'shell', 'web.open'],
     ['search', 'github.search', 'github.search'], ['jira.search', 'github.search', 'jira.search']].each do |written, recipient, expected|
      assert_equal expected, name.call(any.parse_call(block(invoke(written)), recipient)), written
      assert_equal expected, name.call(any.parse_calls(block(invoke(written)), recipient)&.first&.first), written
    end
    assert_equal 'shell', name.call(any.parse_calls(nameless, 'shell')&.first&.first)
  end

  # More slips of long conversations, from the original (#2 and #26 there).
  def test_parse_calls_rescues_slips
    chat = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'user', 'content'=>'Hi'}], [WEATHER], 'auto', reasoning: 'low')
    arguments = ->(text) { chat.parse_calls(text, 'get_weather')&.first&.map { |call| JSON.parse(call.dig(:function, :arguments)) } }
    assert_equal [{'city'=>'Paris'}], arguments.call(block(invoke).gsub('atem:', 'atem :').gsub('<atem', '< atem').gsub('</atem', '</ atem'))
    # The name without its attribute, and the block closed by the call's tag.
    city, days = '<atem:parameter name="city">Paris</atem:parameter>', '<atem:parameter name="days">3</atem:parameter>'
    slipped = "<atem:function_calls>\n<atem:invoke=\"get_weather\">\n#{city}\n#{days}\n</atem:invoke>\n</atem:invoke>"
    assert_nil chat.parse_call(slipped, 'get_weather')
    calls, around = chat.parse_calls(slipped, 'get_weather')
    assert_equal [[{'city'=>'Paris', 'days'=>3}], ''], [calls&.map { |call| JSON.parse(call.dig(:function, :arguments)) }, around]
    # Only the end of an open block may be wrong, and no value is cut where it
    # shows the end of a call.
    ["#{slipped}\n</atem:invoke>", slipped.delete_prefix("<atem:function_calls>\n"),
     slipped.sub('Paris', "Paris</atem:parameter>\n</atem:invoke>")].each { |text| assert_nil arguments.call(text), text }
    # A broken parameter leaves the message as text: without it, an argument or
    # the next call could be lost.
    ["junk\n#{city}", "#{city}\njunk\n#{days}", %(<atem:parameter name="city">a</atem:parameter> b</atem:parameter>\n#{days}),
     %(#{city}\n<atem:parameter name="days">3)].each { |text| assert_nil arguments.call(block("<atem:invoke name=\"get_weather\">\n#{text}\n</atem:invoke>")), text }
    shown = 'see <atem:parameter name="days">3'
    assert_equal [{'city'=>shown}], arguments.call("Hi\n#{block(invoke('get_weather', shown))}")
  end

  # Nor does a call of an undeclared function run with part of its arguments.
  def test_no_undeclared_call_is_cut
    chat = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'user', 'content'=>'Hi'}], [WEATHER], 'auto', reasoning: 'low', undeclared: true)
    city = '<atem:parameter name="city">Paris</atem:parameter>'
    ["<atem:invoke name=\"x\">\njunk\n#{city}\n</atem:invoke>", "<atem:invoke>\n#{city}\n<atem:parameter name=\"days\">3\n</atem:invoke>",
     "<atem:invoke name=\"\">#{city}</atem:invoke>"].each { |text| assert_nil chat.parse_calls(block(text), 'x'), text }
    [block(invoke('x'), invoke('y', 'Rome')), "<atem:function_calls>\n<atem:invoke>\n#{city}\n</atem:invoke>\n</atem:invoke>"].each do |whole|
      (1..whole.rindex('</atem:invoke>')).each do |n|
        cut = whole[0, n]
        calls, = chat.parse_calls(cut, 'x')
        # Only a cut right after a call leaves a complete message.
        assert_equal [(1 if cut.match?(%r{</atem:invoke>\s*\z}))], [calls&.size], cut
      end
    end
  end

  # The server maps a Muse turn's messages to reasoning, content and calls.
  START, BODY, ENDING = 900, 901, 902
  PIECES = {START=>'<|start|>', BODY=>'<|message|>', ENDING=>'<|eom|>'}.freeze

  def reply(tokens, pieces, tools: [], tolerant: false, undeclared: false, **fields)
    server = Citri::Engine::MuseGlimmer15::RX7900XTX.allocate
    server.instance_variable_set(:@undeclared_tool_calls, undeclared)
    {context_size: 4096, model_id: 'muse', reasoning: 'low', default_seed: 1, sampling_options: {}, specials: [],
     message_start: START, message_body: BODY, message_end: ENDING, draft: nil, tolerant_tool_calls: tolerant}.each { |k, v| server.instance_variable_set(:"@#{k}", v) }
    model = Struct.new(:metadata).new({'general.sampling.temp'=>1.0})
    server.instance_variable_set(:@model, model)
    cache = Struct.new(:cached_tokens).new(0)
    generate = lambda do |ids, limit, timings:, **, &emit|
      timings.start_prompt(ids.size, 0)
      timings.finish_prompt
      tokens.each(&emit)
    end
    cache.define_singleton_method(:generate, generate)
    server.instance_variable_set(:@cache, cache)
    env = Rack::MockRequest.env_for('/v1/chat/completions', method: 'POST', 'CONTENT_TYPE' => 'application/json',
                                    input: JSON.generate(messages: [{role: 'user', content: 'Hi'}], tools: tools, **fields))
    _, _, body = Citri::Engine::MuseGlimmer15::RX7900XTX::Vocab.stub(:tokens, [11, 12]) do
      Citri::Engine::MuseGlimmer15::RX7900XTX::Vocab.stub(:piece, ->(_, i) { PIECES[i] || pieces.fetch(i) }) { server.call(env) }
    end
    JSON.parse(body.join).dig('choices', 0)
  end

  def test_messages_become_reasoning_content_and_calls
    pieces = [' to=self', 'think', 'assistant to=commentary', 'Checking.', 'assistant to=get_weather',
              %(<atem:function_calls>\n<atem:invoke name="get_weather">\n<atem:parameter name="city">Paris</atem:parameter>\n</atem:invoke>\n</atem:function_calls>)]
    choice = reply([0, BODY, 1, ENDING, START, 2, BODY, 3, ENDING, START, 4, BODY, 5], pieces, tools: [WEATHER])
    message = choice['message']
    assert_equal ['think', 'Checking.'], message.values_at('reasoning_content', 'content')
    assert_equal({'city'=>'Paris'}, JSON.parse(message.dig('tool_calls', 0, 'function', 'arguments')))
    assert_equal 'tool_calls', choice['finish_reason']
    choice = reply([0, BODY, 1, ENDING, START, 2, BODY, 3], [' to=self', 'think', 'assistant to=user', 'Done.'])
    assert_equal ['think', 'Done.', 'stop'], [*choice['message'].values_at('reasoning_content', 'content'), choice['finish_reason']]
  end

  # The prompt cache learns where the system message ends, but not for raw
  # completions, which have none.
  def test_the_end_of_the_system_message
    [[true, 3], [false, nil]].each do |chat, expected|
      server = Citri::Engine::MuseGlimmer15::RX7900XTX.allocate
      given = :none
      cache = Object.new
      cache.define_singleton_method(:generate) { |_ids, _limit, system_end: :missing, **| given = system_end }
      cache.define_singleton_method(:cached_tokens) { 0 }
      server.instance_variable_set(:@cache, cache)
      server.instance_variable_set(:@turn_end, 903)
      conversation = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'user', 'content'=>'Hi'}], [], 'auto', reasoning: 'low') if chat
      prepared = Citri::Engine::MuseGlimmer15::RX7900XTX::Prepared.new([1, 2, 903, 4, 903, 5], nil, conversation, {})
      server.complete(prepared, Citri::OpenAI::Request.new(stops: [], reuse: true), 0, Citri::OpenAI::Timings.new) {}
      assert_equal [expected], [given]
    end
  end

  # A conversation that goes on asks for the date that it began with; a new one
  # begins today.
  def test_the_date_of_a_conversation
    [['user', true, [5, 6, 903]], ['assistant', true, [5, 60, 903]], ['assistant', false, [5, 6, 903]]].each do |role, reuse, expected|
      server = Citri::Engine::MuseGlimmer15::RX7900XTX.allocate
      given = nil
      cache = Object.new
      cache.define_singleton_method(:generate) { |ids, _limit, **| given = ids }
      cache.define_singleton_method(:cached_tokens) { 0 }
      cache.define_singleton_method(:with_its_date) { |ids, date, system_end, key| [system_end, key] == [3, 'k'] ? ids.dup.tap { |changed| changed[date] = 60 } : raise }
      {cache: cache, date: 1..1, turn_end: 903}.each { |k, v| server.instance_variable_set(:"@#{k}", v) }
      conversation = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'user', 'content'=>'Hi'}, {'role'=>role, 'content'=>'Hm'}], [], 'auto', reasoning: 'low')
      prepared = Citri::Engine::MuseGlimmer15::RX7900XTX::Prepared.new([5, 6, 903], nil, conversation, {})
      server.complete(prepared, Citri::OpenAI::Request.new(stops: [], reuse: reuse, cache_key: 'k'), 0, Citri::OpenAI::Timings.new) {}
      assert_equal expected, given
    end
  end

  # Where the date is in every chat, for the cache: the tokens that change with it.
  def test_where_the_date_is
    server = Citri::Engine::MuseGlimmer15::RX7900XTX.allocate
    prompts = []
    tokens = ->(_, _, text, *) { prompts << unmarked(text); unmarked(text)[/\A.*?Current date: [0-9-]+/m].scan(/\d{1,3}|\D/) }
    range = Citri::Engine::MuseGlimmer15::RX7900XTX::Chat.stub(:tokens, tokens) { server.send(:date_range) }
    today = Citri::Engine::MuseGlimmer15::RX7900XTX::MuseChat.new([{'role'=>'user', 'content'=>'Hi'}], [], 'auto', reasoning: 'low').prompt
    assert_equal Time.now.strftime('%Y-%m-%d'), tokens.call(nil, nil, today)[range].join
    assert_equal 2, prompts.first(2).uniq.size
  end

  def test_tolerant_tool_calls_are_an_option
    body = "Two cities.\n#{block(invoke, invoke('get_weather', 'Rome'))}"
    pieces = ['assistant to=get_weather', body]
    choice = reply([0, BODY, 1], pieces, tools: [WEATHER])
    assert_equal [body, nil, 'stop'], [*choice['message'].values_at('content', 'tool_calls'), choice['finish_reason']]
    choice = reply([0, BODY, 1], pieces, tools: [WEATHER], tolerant: true)
    calls = choice['message']['tool_calls']
    assert_equal ['Two cities.', 'tool_calls'], [choice['message']['content'], choice['finish_reason']]
    assert_equal %w[Paris Rome], calls.map { |c| JSON.parse(c.dig('function', 'arguments'))['city'] }
    cut = body[0, body.index('Rome')+2]
    choice = reply([0, BODY, 1], ['assistant to=get_weather', cut], tools: [WEATHER], tolerant: true)
    assert_equal [cut, nil], choice['message'].values_at('content', 'tool_calls')
  end

  # Some agents describe functions in their instructions, or take them away
  # during a conversation, and answer a call that they do not know.
  def test_calls_of_undeclared_functions_are_an_option
    body = block(invoke('preview', 'New & York'))
    ask = ->(text, **options) { reply([0, BODY, 1], ['assistant to=preview', text], tools: [WEATHER], **options).then { |c| [*c['message'].values_at('content', 'tool_calls'), c['finish_reason']] } }
    assert_equal [body, nil, 'stop'], ask.call(body)
    assert_equal [body, nil, 'stop'], ask.call(body, tolerant: true)
    names = ->(calls) { calls.map { |c| [c.dig('function', 'name'), JSON.parse(c.dig('function', 'arguments'))['city']] } }
    [false, true].each do |tolerant|
      content, calls, reason = ask.call(body, undeclared: true, tolerant: tolerant)
      assert_equal [nil, [['preview', 'New & York']], 'tool_calls'], [content, names.call(calls), reason]
      cut = body[0, body.index('York')]
      assert_equal [cut, nil, 'stop'], ask.call(cut, undeclared: true, tolerant: tolerant)
    end
    # A declared function with a namespace that no tool has is that function,
    # with its types, or text as without the option; never one of another name.
    prefixed = block(%(<atem:invoke name="functions.get_weather">\n<atem:parameter name="days">3</atem:parameter>\n</atem:invoke>))
    assert_equal [prefixed, nil, 'stop'], ask.call(prefixed, undeclared: true)
    _, calls, = ask.call(prefixed, undeclared: true, tolerant: true)
    assert_equal ['get_weather', {'days' => 3}], [calls[0].dig('function', 'name'), JSON.parse(calls[0].dig('function', 'arguments'))]
    _, calls, = ask.call(block(invoke('functions.get_weather', 'Rome'), invoke('web.open', 'Oslo')), undeclared: true, tolerant: true)
    assert_equal [%w[get_weather Rome], %w[web.open Oslo]], names.call(calls)
    # Without tools there is nothing to call, so all is text.
    assert_equal [body, nil, 'stop'], ask.call(body, undeclared: true, tool_choice: 'none')
    choice = reply([0, BODY, 1], ['assistant to=preview', body], undeclared: true)
    assert_equal [body, nil], choice['message'].values_at('content', 'tool_calls')
  end

  # The header's name goes with the call to the client.
  def test_a_call_under_the_name_of_its_header
    choice = reply([0, BODY, 1], ['assistant to=get_weather', block(invoke('get_weather.get_weather'))], tools: [WEATHER])
    assert_equal ['get_weather', 'tool_calls'], [choice.dig('message', 'tool_calls', 0, 'function', 'name'), choice['finish_reason']]
    choice = reply([0, BODY, 1], ['assistant to=get_weather', block(invoke.sub(' name="get_weather"', ''))], tools: [WEATHER], tolerant: true)
    assert_equal ['get_weather', 'tool_calls'], [choice.dig('message', 'tool_calls', 0, 'function', 'name'), choice['finish_reason']]
  end

  # An agent takes such a text for the answer and stops. Not those that the
  # limit of tokens cut, nor what the user may be meant to see.
  def test_the_log_shows_a_call_that_cannot_be_read
    log = ->(to, text, **options) { capture_io { reply([0, BODY, 1], ["assistant to=#{to}", text], tools: [WEATHER], **options) }.last.lines.grep_v(/chatcmpl/).join }
    broken = %(<atem:invoke name="get_weather">\n<atem:parameter name="city">Paris)
    [false, true].each { |tolerant| assert_equal "citri: a call of get_weather cannot be read, and goes out as text: #{broken.inspect}\n", log.call('get_weather', broken, tolerant: tolerant) }
    assert_empty log.call('get_weather', block(invoke))
    assert_empty log.call('user', broken)
    assert_empty log.call('get_weather', broken, max_tokens: 3)
    # One may carry a whole file.
    long = log.call('get_weather', "#{broken}#{'x'*9000}the end")
    assert_includes long, 'name=\"city\">Paris'
    assert_match(/the end" \(#{broken.size+9007} characters\)\n\z/, long)
    assert_operator long.size, :<, 1000
  end

  # Clients that ask for no reasoning, as for a title, get the least there is.
  def test_no_effort_is_the_least_effort
    server = Citri::Engine::MuseGlimmer15::RX7900XTX.allocate
    {model: Struct.new(:metadata).new({}), sampling_options: {}, specials: [], reasoning: 'xhigh'}.each { |k, v| server.instance_variable_set(:"@#{k}", v) }
    strength = lambda do |fields|
      data = {'messages' => [{'role' => 'user', 'content' => 'Hi'}], **fields}
      request = Citri::OpenAI::Request.new(chat: true, data: data, sampling: {})
      Citri::Engine::MuseGlimmer15::RX7900XTX::Chat.stub(:tokens, [11]) { server.prepare(request).conversation.prompt[/Reasoning strength: (\d+)/, 1] }
    end
    assert_equal %w[512 8 8 8 256], [{}, {'reasoning_effort' => 'none'}, {'reasoning_effort' => 'minimal'},
                                     {'chat_template_kwargs' => {'reasoning_effort' => 'none'}}, {'reasoning_effort' => 'high'}].map(&strength)
    assert_match(/low, medium, high, xhigh/, assert_raises(ArgumentError) { strength.call('reasoning_effort' => 'off') }.message)
  end
end
