require 'minitest/autorun'
require 'socket'
require 'stringio'
require 'tmpdir'
require 'rack/mock_request'
require_relative '../lib/citri/open_ai'
require_relative '../lib/citri/server'
require_relative '../lib/citri/launcher'
require_relative '../lib/citri/local_client'

class OpenAITest < Minitest::Test
  # Each prompt character is a token; generation yields the given pieces.
  class Engine
    include Citri::OpenAI
    Prepared = Struct.new(:prompt_tokens, :request)
    attr_reader :model_id, :context_size, :default_seed, :max_output_tokens, :requests
    attr_accessor :pieces, :failure

    def initialize(pieces: [], seed: nil, max_output_tokens: nil)
      @model_id, @context_size, @pieces, @default_seed, @max_output_tokens = 'fake', 16, pieces, seed, max_output_tokens
      @requests = []
    end

    def properties = {modalities: {vision: false}}

    def prepare(request)
      text = request.chat ? request.data.fetch('messages').map { |m| m.fetch('content') }.join : request.data['prompt']
      raise ArgumentError, 'expected a nonempty text prompt' unless text.is_a?(String) && !text.empty?
      Prepared.new(text.size, request)
    end

    def complete(prepared, request, limit, timings)
      @requests << [request, limit]
      timings.start_prompt(prepared.prompt_tokens, 0)
      timings.advance_prompt(prepared.prompt_tokens)
      raise failure if failure
      timings.finish_prompt
      output = Output.new(request.stops) { |s| yield :content, s }
      reason = catch(:stop) do
        @pieces.first(limit).each do |piece|
          timings.record_token
          throw :stop, 'stop' unless output.write(piece)
        end
        output.finish
        timings.predicted_n == limit ? 'length' : 'stop'
      end
      [reason, 0]
    end

    def close; end
  end

  def post(app, path, data)
    env = Rack::MockRequest.env_for(path, method: 'POST', input: JSON.generate(data), 'CONTENT_TYPE' => 'application/json')
    status, headers, body = app.call(env)
    text = if body.respond_to?(:call)
             io = StringIO.new
             body.call(io)
             io.string
           else
             body.join
           end
    [status, headers, text]
  end

  def get(app, path) = app.call(Rack::MockRequest.env_for(path))

  def quiet = capture_io { return yield }

  # Timings on a clock that advances only when told to.
  class ManualTimings < Citri::OpenAI::Timings
    attr_accessor :now
    private def clock = @now
  end

  def test_excluded_time_counts_as_neither_prefill_nor_decode
    t = ManualTimings.new
    t.now = 0.0
    t.start_prompt(10, 0)
    t.now = 100.0
    t.excluded { t.now = 150.0 }
    t.advance_prompt(10)
    t.now = 200.0
    t.excluded { t.now = 230.0 }
    t.finish_prompt
    t.record_token
    t.now = 300.0
    t.excluded { t.now = 340.0 }
    t.now = 400.0
    t.record_token
    h = t.to_h
    assert_equal 150.0, h[:prompt_ms]
    assert_equal 130.0, h[:predicted_ms]
  end

  def test_models_props_and_errors
    engine = Engine.new
    status, _, body = get(engine, '/v1/models')
    assert_equal [200, ['fake']], [status, JSON.parse(body.join)['data'].map { |m| m['id'] }]
    props = JSON.parse(get(engine, '/props')[2].join)
    assert_equal ['model', 'fake', 1, {'vision'=>false}], props.values_at('role', 'model_alias', 'total_slots', 'modalities')
    assert_equal 404, get(engine, '/v1/nothing')[0]
    assert_equal 405, get(engine, '/v1/completions')[0]
    env = Rack::MockRequest.env_for('/v1/completions', method: 'POST', input: '{', 'CONTENT_TYPE' => 'application/json')
    status, _, body = quiet { engine.call(env) }
    assert_equal [400, 'Invalid JSON'], [status, JSON.parse(body.join).dig('error', 'message')]
    status, _, body = quiet { post(engine, '/v1/completions', model: 'other', prompt: 'x') }
    assert_equal [200, 'fake'], [status, JSON.parse(body.is_a?(Array) ? body.join : body)['model']]
  end

  # Some clients send every optional field, and null for those not used.
  def test_null_is_a_field_that_is_not_there
    optional = %i[n stream stream_options temperature top_p top_k min_p seed stop max_tokens max_completion_tokens frequency_penalty
                  presence_penalty logprobs logit_bias response_format timings_per_token return_progress cache_prompt prompt_cache_key]
    engine = Engine.new(pieces: %w[a b])
    status, _, body = quiet { post(engine, '/v1/chat/completions', messages: [{role: 'user', content: 'Hi'}], **optional.to_h { |field| [field, nil] }) }
    assert_equal 200, status, body
    assert_equal 'ab', JSON.parse(body).dig('choices', 0, 'message', 'content')
  end

  def test_stop_across_utf8_and_token_boundaries
    engine = Engine.new(pieces: ["\xe2".b, "\x82\xacST".b, 'OP and more', 'unseen'])
    _, _, body = quiet { post(engine, '/v1/chat/completions', messages: [{role: 'user', content: 'Hi'}], stop: ['STOP', 'END']) }
    reply = JSON.parse(body)
    assert_equal ['€', 'stop', 3], [reply.dig('choices', 0, 'message', 'content'), reply.dig('choices', 0, 'finish_reason'),
                                   reply.dig('usage', 'completion_tokens')]
  end

  def test_stream_usage_and_progress
    engine = Engine.new(pieces: %w[a b c])
    status, headers, body = quiet do
      post(engine, '/v1/chat/completions', messages: [{role: 'user', content: 'Hi'}], max_tokens: 2, stream: true,
           return_progress: true, stream_options: {include_usage: true})
    end
    assert_equal [200, 'text/event-stream'], [status, headers['content-type']]
    frames = body.split("\n\n").map { |line| line.delete_prefix('data: ') }
    assert_equal '[DONE]', frames.pop
    frames.map! { |f| JSON.parse(f) }
    progress = frames.filter_map { |f| f['prompt_progress'] }
    assert_equal [0, 2, 2], progress.map { |p| p['processed'] }
    deltas = frames.filter_map { |f| f.dig('choices', 0, 'delta')&.values&.first }
    assert_equal %w[assistant a b], deltas
    assert_equal 'length', frames[-2].dig('choices', 0, 'finish_reason')
    assert_equal 4, frames.last.dig('usage', 'total_tokens')
  end

  def test_limits_seeds_and_pre_encode
    engine = Engine.new(pieces: %w[a], seed: 5, max_output_tokens: 3)
    quiet do
      post(engine, '/v1/completions', prompt: 'abcd')
      post(engine, '/v1/completions', prompt: 'abcd', max_tokens: 50, seed: 9)
      post(engine, '/v1/completions', prompt: 'abcd', n_predict: 0)
    end
    assert_equal [[5, 3], [9, 12], [5, 0]], engine.requests.map { |r, limit| [r.seed, limit] }
    engine = Engine.new
    quiet { 3.times { post(engine, '/v1/completions', prompt: 'x') } }
    assert_equal 3, engine.requests.map { |r, _| r.seed }.uniq.size
    status, _, body = quiet { post(engine, '/v1/completions', prompt: 'x' * 16) }
    assert_equal [400, 'prompt has 16 tokens with a context size of 16'], [status, JSON.parse(body).dig('error', 'message')]
  end

  def test_rejects_bad_requests_before_streaming
    engine = Engine.new
    [{messages: []}, {prompt: 'x', max_tokens: 0}, {prompt: 'x', stop: 7}, {prompt: 'x', seed: 'one'}].each do |data|
      status, headers, body = quiet { post(engine, data.key?(:prompt) ? '/v1/completions' : '/v1/chat/completions', data.merge(stream: true)) }
      assert_equal [400, 'application/json', 'invalid_request_error'], [status, headers['content-type'], JSON.parse(body).dig('error', 'type')]
    end
  end

  # Else nobody knows why an agent got no answer. But some programs ask every
  # port for paths of theirs, hundreds of times a day.
  def test_the_log_says_why_a_request_was_refused
    engine = Engine.new
    log = ->(path, **data) { capture_io { data.empty? ? get(engine, path) : post(engine, path, data) }.last }
    assert_equal "citri: refused with 400: prompt has 16 tokens with a context size of 16\n", log.call('/v1/completions', prompt: 'x'*16)
    assert_equal "citri: refused with 400: seed must be an integer\n", log.call('/v1/completions', prompt: 'x', seed: 'one', stream: true)
    assert_empty log.call('/v1/nothing')
    assert_empty log.call('/v1/completions')
    engine.failure = IOError.new('spill failed')
    failed = log.call('/v1/completions', prompt: 'x')
    assert_includes failed, 'spill failed'
    refute_includes failed, 'refused with'
  end

  # Clients ask again without the format when the error names it: Hermes does so
  # for the titles of its conversations.
  def test_names_the_format_that_it_cannot_give
    format = {type: 'json_schema', json_schema: {name: 'title', schema: {type: 'object'}}}
    status, _, body = quiet { post(Engine.new, '/v1/chat/completions', messages: [{role: 'user', content: 'x'}], response_format: format) }
    assert_equal [400, 'response_format is not supported: only text output is'], [status, JSON.parse(body).dig('error', 'message')]
  end

  def test_stream_reports_inference_errors_and_closes
    engine = Engine.new
    engine.failure = IOError.new('spill failed')
    out, log = capture_io { post(engine, '/v1/completions', prompt: 'x', stream: true) }
    assert_includes log, 'spill failed'
    _ = out
    _, _, body = quiet { post(engine, '/v1/completions', prompt: 'x', stream: true) }
    assert_includes body, 'Inference failed'
    assert_match(/data: \[DONE\]\n\n\z/, body)
  end

  def test_disconnect_raises_cancelled_inside_the_engine = [Errno::EPIPE, Errno::ECONNABORTED, Errno::ETIMEDOUT].each { |error| disconnect(error) }

  def disconnect(error)
    engine = Engine.new(pieces: %w[a b c d])
    env = Rack::MockRequest.env_for('/v1/completions', method: 'POST', input: JSON.generate(prompt: 'x', stream: true),
                                    'CONTENT_TYPE' => 'application/json')
    _, _, body = engine.call(env)
    socket = Object.new
    writes = 0
    socket.define_singleton_method(:write) { |data| (writes += 1) == 2 ? raise(error) : data.bytesize }
    socket.define_singleton_method(:close) { }
    quiet { body.call(socket) }
    assert_equal 2, writes
    refute Citri::OpenAI::SLOT.locked?
  end

  # Comments keep a silent stream alive, here every 10 ms, and find out that
  # the client is gone.
  def with_quick_comments
    seconds = Citri::OpenAI.send(:remove_const, :KEEPALIVE_SECONDS)
    Citri::OpenAI.const_set(:KEEPALIVE_SECONDS, 0.01)
    yield
  ensure
    Citri::OpenAI.send(:remove_const, :KEEPALIVE_SECONDS)
    Citri::OpenAI.const_set(:KEEPALIVE_SECONDS, seconds)
  end

  def stream(engine, &write)
    env = Rack::MockRequest.env_for('/v1/completions', method: 'POST', input: JSON.generate(prompt: 'x', stream: true),
                                    'CONTENT_TYPE' => 'application/json')
    socket = Object.new
    socket.define_singleton_method(:write, &write)
    socket.define_singleton_method(:close) { }
    engine.call(env)[2].call(socket)
  end

  def test_disconnect_while_prefilling_stops_at_the_next_batch
    batches, cancelled = 0, false
    engine = Engine.new
    engine.define_singleton_method(:complete) do |_prepared, _request, _limit, timings|
      timings.start_prompt(200, 0)
      200.times { sleep 0.005; batches += 1; timings.advance_prompt(1) }
      raise 'prefilled to the end for no one'
    rescue Citri::Cancelled
      cancelled = true
      raise
    end
    quiet { with_quick_comments { stream(engine) { |_| raise Errno::ECONNRESET } } }
    assert cancelled
    assert_operator batches, :<, 100
    refute Citri::OpenAI::SLOT.locked?
  end

  # An engine that takes its time for tokens that it does not pass on, as while
  # the model writes a function call.
  def silent_engine
    engine = Engine.new
    seen = {tokens: 0, cancelled: false}
    engine.define_singleton_method(:complete) do |_prepared, _request, _limit, timings|
      timings.start_prompt(1, 0)
      timings.advance_prompt(1)
      timings.finish_prompt
      yield if block_given?
      100.times { sleep 0.01; timings.record_token; seen[:tokens] += 1 }
      ['length', 0]
    rescue Citri::Cancelled
      seen[:cancelled] = true
      raise
    end
    [engine, seen]
  end

  def test_disconnect_while_a_call_is_written_stops_it
    engine, seen = silent_engine
    writes = 0
    quiet { with_quick_comments { stream(engine) { |data| (writes += 1) > 1 ? raise(Errno::ECONNRESET) : data.bytesize } } }
    assert seen[:cancelled]
    assert_operator seen[:tokens], :<, 50
    refute Citri::OpenAI::SLOT.locked?
  end

  # Both ends of a connection.
  def connection
    server = TCPServer.new('127.0.0.1', 0)
    client = TCPSocket.new('127.0.0.1', server.addr[1])
    yield server.accept, client
  ensure
    server&.close
    client&.close
  end

  def buffered(engine, socket)
    env = Rack::MockRequest.env_for('/v1/completions', method: 'POST', input: JSON.generate(prompt: 'x'),
                                    'CONTENT_TYPE' => 'application/json', Citri::OpenAI::CLIENT => socket)
    quiet { with_quick_comments { engine.call(env) } }
  end

  # A reply in one piece writes nothing before it is done, so it does not
  # notice by itself that nobody waits for it.
  def test_a_reply_in_one_piece_stops_when_its_client_leaves
    connection do |socket, client|
      engine, seen = silent_engine { client.close }
      # Nobody reads the reply, and the server must not look for another request
      # on this connection.
      assert_equal [499, 'close', []], buffered(engine, socket).then { |status, headers, body| [status, headers['connection'], body] }
      assert seen[:cancelled]
      assert_operator seen[:tokens], :<, 50
      refute Citri::OpenAI::SLOT.locked?
    end
  end

  def test_a_reply_in_one_piece_goes_on_while_its_client_waits
    connection do |socket, client|
      engine, seen = silent_engine
      assert_equal 200, buffered(engine, socket)[0]
      client.write("GET /health HTTP/1.1\r\n") # the next request, already on its way
      assert_equal 200, buffered(engine, socket)[0]
      assert_equal 'G', socket.getc # and with input that Ruby read ahead
      assert_equal 200, buffered(engine, socket)[0]
      assert_equal [300, false], seen.values_at(:tokens, :cancelled)
    end
  end

  def test_a_request_whose_client_left_while_it_waited_does_not_run
    engine = Engine.new(pieces: %w[a])
    left = Queue.new
    Citri::OpenAI::SLOT.lock
    waiting = Thread.new { quiet { with_quick_comments { stream(engine) { |_| left << true; raise Errno::EPIPE } } } }
    left.pop
    sleep 0.05
    Citri::OpenAI::SLOT.unlock
    waiting.join
    assert_empty engine.requests
    refute Citri::OpenAI::SLOT.locked?
  end

  def test_server_routes_api_and_ui_files
    Dir.mktmpdir do |ui|
      File.write(File.join(ui, 'index.html'), '<html>')
      File.write(File.join(ui, 'app.webmanifest'), '{}')
      app = Citri::Server.app(Engine.new, ui)
      status, headers, body = app.call(Rack::MockRequest.env_for('/'))
      assert_equal [200, 'text/html', '<html>'], [status, headers['content-type'], (+'').tap { |s| body.each { |part| s << part } }]
      assert_equal 'application/manifest+json', app.call(Rack::MockRequest.env_for('/app.webmanifest'))[1]['content-type']
      assert_equal 'ok', JSON.parse(app.call(Rack::MockRequest.env_for('/health'))[2].join)['status']
      assert_equal 404, app.call(Rack::MockRequest.env_for('/missing.js'))[0]
    end
  end

  def test_loopback_listener_checks_host_before_serving_ui_or_api
    Dir.mktmpdir do |ui|
      File.write(File.join(ui, 'index.html'), 'hello')
      engine = Engine.new
      app = Citri::Server.app(engine, ui, host: '127.0.0.1')
      %w[127.0.0.1:8080 127.0.0.2 localhost LOCALHOST.:8000 [::1] [::1]:1234].each do |host|
        assert_equal 200, app.call(Rack::MockRequest.env_for('/health', 'HTTP_HOST' => host))[0], host
      end
      hosts = [nil, '', 'example.org', 'localhost.example.org', '127.0.0.1,localhost', '127.0.0.999',
               'localhost:65536', 'localhost:', 'user@localhost', '::1', '[::2]', '[127.0.0.1]']
      _, log = capture_io do
        hosts.each do |host|
          %w[/ /health /v1/chat/completions].each do |path|
            env = Rack::MockRequest.env_for(path, 'HTTP_X_FORWARDED_HOST' => 'localhost')
            env.delete('HTTP_HOST')
            env['HTTP_HOST'] = host if host
            status, _, body = app.call(env)
            assert_equal 400, status, "#{path} Host: #{host.inspect}"
            assert_includes body.join, 'answers only requests sent to "http://localhost"'
          end
        end
      end
      assert_equal hosts.size * 3, log.scan(/^citri: .* refused: /).size
      assert_includes log, 'citri: A request without Host refused'
      assert_empty engine.requests
    end
  end

  def test_listener_address_controls_host_check
    Dir.mktmpdir do |ui|
      %w[localhost ::1 127.0.0.2].each do |host|
        app = Citri::Server.app(Engine.new, ui, host: host)
        _, log = capture_io do
          assert_equal 400, app.call(Rack::MockRequest.env_for('/health', 'HTTP_HOST' => 'example.org'))[0]
        end
        assert_includes log, 'citri: Host "example.org" refused'
      end
      %w[0.0.0.0 ::].each do |host|
        app = Citri::Server.app(Engine.new, ui, host: host)
        assert_equal 200, app.call(Rack::MockRequest.env_for('/health', 'HTTP_HOST' => 'example.org'))[0]
      end
    end
  end

  # llama-server's id_task counts requests, so that a program that looks now
  # and then can tell that somebody used the server in between.
  def test_slots_name_the_latest_request
    engine = Engine.new(pieces: %w[a])
    task = -> { JSON.parse(get(engine, '/slots')[2].join).dig(0, 'id_task') }
    assert_equal(-1, task.call)
    quiet { 2.times { post(engine, '/v1/completions', prompt: 'x') } }
    assert_equal 1, task.call
    quiet { post(engine, '/v1/completions', prompt: '') } # refused, so it is none
    assert_equal 1, task.call
  end

  def test_observers_see_each_completion
    engine = Engine.new(pieces: %w[he llo])
    events = []
    engine.observe { |event, fields| events << [event, fields] }
    engine.observe { |*| raise 'broken observer' }
    _, log = capture_io do
      status, _, body = post(engine, '/v1/chat/completions', {'messages' => [{'role' => 'user', 'content' => 'abc'}]})
      assert_equal 200, status
      assert_equal 'hello', JSON.parse(body).dig('choices', 0, 'message', 'content')
    end
    assert_includes log, 'citri: an observer failed on start: RuntimeError: broken observer'
    kinds = events.map(&:first)
    assert_equal :start, kinds.first
    assert_equal :finish, kinds.last
    id = events.first.last[:id]
    assert events.all? { |_, fields| fields[:id] == id }
    assert_equal({id: id, prompt_tokens: 3, limit: 13}, events.first.last)
    assert_equal [{id: id, field: :content}] * 2, events.select { |_, f| f.key?(:field) }.map(&:last)
    finish = events.last.last
    assert_equal ['stop', nil], finish.values_at(:finish, :error)
    assert_equal 2, finish.dig(:usage, :completion_tokens)
    assert_equal 2, finish.dig(:timings, :predicted_n)
    refute finish[:timings].key?(:draft_n)
  end

  def test_observers_see_streamed_progress_and_failures
    engine = Engine.new(pieces: %w[a b])
    events = []
    engine.observe { |event, fields| events << [event, fields] }
    quiet do
      post(engine, '/v1/completions', {'prompt' => 'abcd', 'stream' => true, 'return_progress' => true})
    end
    progress = events.select { |event, f| event == :progress && f.key?(:processed) }.map(&:last)
    assert_equal [0, 4, 4], progress.map { |f| f[:processed] }
    assert_equal 'stop', events.last.last[:finish]
    events.clear
    engine.failure = RuntimeError.new('device lost')
    quiet { post(engine, '/v1/completions', {'prompt' => 'abcd'}) }
    finish = events.last.last
    assert_equal ['error', nil, 'RuntimeError'], finish.values_at(:finish, :usage, :error)
  end

  def test_timings_report_drafts_as_llama_server
    timings = Citri::OpenAI::Timings.new
    timings.start_prompt(1, 0)
    timings.finish_prompt
    timings.record_token
    timings.record_drafts(7, 4)
    timings.record_drafts(7, 3)
    assert_equal [14, 7], timings.to_h.values_at(:draft_n, :draft_n_accepted)
  end

  def test_session_file_names_follow_llama_server
    %w[chat chat.bin a.b-c_d 会話].each { |name| assert Citri::OpenAI.valid_filename?(name), name }
    ['', 'a/b', 'a\\b', '../x', 'x..y', '.', 'a.', ' a', 'a ', "a\u0001", 'a:b', 'a*', 'a?', 'a"b', 'a<b', 'a|b',
     "a\uFF0Eb", "a\u2215b", 'x' * 256, "\xff".b, nil, 3].each { |name| refute Citri::OpenAI.valid_filename?(name), name.inspect }
  end

  # The cache side of the slot actions, recording what the server asked.
  class SlotCache
    attr_reader :calls
    def initialize = @calls = []
    def fingerprint = 'fake'
    def save_session(path) = (@calls << [:save, path]; [12, 345])
    def restore_session(path)
      raise ArgumentError, 'no such session' unless path.end_with?('kept')
      @calls << [:restore, path]
      [12, 345]
    end
  end

  def test_slot_actions_save_and_restore_sessions
    engine = Engine.new
    slots = ->(path, body) { quiet { post(engine, path, body) } }
    status, _, body = slots.('/slots/0?action=save', {'filename' => 'kept'})
    assert_equal 501, status
    assert_includes JSON.parse(body).dig('error', 'message'), '--slot-save-path'
    engine.slot_save_path = '/sessions'
    assert_equal 501, slots.('/slots/0?action=save', {'filename' => 'kept'})[0]
    cache = SlotCache.new
    engine.define_singleton_method(:prompt_cache) { cache }
    status, _, body = slots.('/slots/0?action=save', {'filename' => 'kept'})
    assert_equal 200, status
    assert_equal({'id_slot' => 0, 'filename' => 'kept', 'n_saved' => 12, 'n_written' => 345}, JSON.parse(body).reject { |k, _| k == 'timings' })
    status, _, body = slots.('/slots/0?action=restore', {'filename' => 'kept'})
    assert_equal [200, 12, 345], [status, *JSON.parse(body).values_at('n_restored', 'n_read')]
    assert_equal [[:save, '/sessions/kept'], [:restore, '/sessions/kept']], cache.calls
    assert_equal 400, slots.('/slots/0?action=restore', {'filename' => 'gone'})[0]
    assert_equal 400, slots.('/slots/0?action=save', {'filename' => '../kept'})[0]
    assert_equal 400, slots.('/slots/0?action=erase', {'filename' => 'kept'})[0]
    assert_equal 400, slots.('/slots/1?action=save', {'filename' => 'kept'})[0]
    assert_equal 405, get(engine, '/slots/0')[0]
  end

  def test_local_client_reads_streamed_and_buffered_replies
    engine = Engine.new(pieces: %w[he llo])
    client = Citri::LocalClient.new(engine)
    text = +''
    quiet do
      client.post('/v1/chat/completions', messages: [{role: 'user', content: 'Hi'}], stream: true) do |event|
        text << event.dig('choices', 0, 'delta', 'content').to_s
      end
    end
    assert_equal 'hello', text
    reply = quiet { client.post('/v1/completions', prompt: 'Hi') }
    assert_equal 'hello', reply.dig('choices', 0, 'text')
    error = quiet { assert_raises(Citri::LocalClient::Error) { client.post('/v1/completions', prompt: '') } }
    assert_equal 'expected a nonempty text prompt', error.message
  end

  def test_event_parser_joins_partial_writes
    events = []
    parser = Citri::LocalClient::EventParser.new { |data| events << data }
    "data: {\"a\":1}\n\ndata: [DONE]\n\n".each_char { |c| parser.write(c) }
    assert_equal ['{"a":1}', '[DONE]'], events
  end

  def test_launcher_options
    launcher, options = Citri::Launcher.parse(%w[-e Qwen4/Mac -I ../x -m unsloth:iq1s --cpu-threads 6 --hybrid-experts=auto
                                                 --enable-mtp --disable-langfix --listen 9000])
    assert_equal({includes: ['../x'], engine: 'Qwen4/Mac', listen: '9000'}, launcher)
    assert_equal({model: 'unsloth:iq1s', cpu_threads: '6', hybrid_experts: 'auto', mtp: true, langfix: false}, options)
    assert_equal true, Citri::Launcher.parse(%w[--listen --model m]).first[:listen]
    assert_equal ['127.0.0.1', 9000], Citri::Launcher.endpoint('9000')
    assert_equal ['::1', 8081], Citri::Launcher.endpoint('[::1]:8081')
    assert_equal ['127.0.0.1', 8080], Citri::Launcher.endpoint(true)
    assert_raises(ArgumentError) { Citri::Launcher.endpoint('99999') }
    assert_raises(ArgumentError) { Citri::Launcher.parse(%w[stray]) }
    assert_raises(ArgumentError) { Citri::Launcher.load_engine('qwen4/mac') }
    assert_raises(ArgumentError) { Citri::Launcher.load_engine('Qwen4/../Mac') }
  end
end
