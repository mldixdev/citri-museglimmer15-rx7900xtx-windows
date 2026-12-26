require 'json'
require 'net/http'
require 'socket'
require 'timeout'
require 'uri'

# A server with OpenAI's chat API.
class ChatServer
  # The longest that a request may take, in seconds.
  PATIENCE = 900

  # finish: why it stopped. first and last: the seconds until its first and
  # last text. least: the fewest cached tokens, where it was asked again.
  Reply = Struct.new(:text, :reasoning, :calls, :finish, :usage, :timings, :pieces, :first, :last, :least, keyword_init: true) do
    def prompt = usage['prompt_tokens'].to_i
    def cached = [usage.dig('prompt_tokens_details', 'cached_tokens').to_i, least].compact.min
    def written = usage['completion_tokens'].to_i
    def speed = format('%d tokens at %.0f/s', written, timings['predicted_per_second'].to_f)
    def reused = "#{cached} of #{prompt} tokens were in the cache"

    def called = calls.map { |call| call[:function][:name] }
    def arguments = calls.map { |call| JSON.parse(call[:function][:arguments]) }
    # As the next request gives it back.
    def message = {role: 'assistant', content: text, reasoning_content: reasoning, tool_calls: (calls if calls.any?)}.compact
  end

  # A port, a host with its port, or a whole address.
  def self.address(text)
    text = "127.0.0.1:#{text}" if text.match?(/\A\d+\z/)
    uri = URI(text.include?('://') ? text : "http://#{text}")
    raise ArgumentError, "#{text} is no address: for example, http://127.0.0.1:8080" if !uri.is_a?(URI::HTTP) || uri.host.to_s.empty?
    uri
  rescue URI::InvalidURIError
    raise ArgumentError, "#{text} is no address: for example, http://127.0.0.1:8080"
  end

  # The server at an address, or the end of the program if there is none.
  def self.find(address)
    server = new(address)
    server.props
    server
  rescue ArgumentError => e
    abort e.message
  rescue SystemCallError, SocketError, IOError, Timeout::Error, Net::ProtocolError, Net::HTTPBadResponse => e
    abort "no server at #{server.uri}: #{e.message}"
  end

  attr_reader :uri

  def initialize(address)
    @uri = self.class.address(address)
  end

  # What the server says of itself: not all do.
  def props
    @props ||= begin
      body = Timeout.timeout(20) { Net::HTTP.get(@uri.host, '/props', @uri.port) }
      JSON.parse(body).then { |found| found.is_a?(Hash) ? found : {} }
    rescue JSON::ParserError
      {}
    end
  end

  def context_size = (size = part_of(props, 'default_generation_settings', 'n_ctx')).is_a?(Integer) ? size : nil
  def vision? = part_of(props, 'modalities', 'vision') != false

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

  def part_of(object, *keys)
    keys.reduce(object) { |found, key| found.is_a?(Hash) ? found[key] : nil }
  end

  def post(path, **body)
    request = Net::HTTP::Post.new(path, 'content-type' => 'application/json')
    request.body = JSON.generate({model: 'default', stream: true, stream_options: {include_usage: true}}.merge(body))
    reply = Reply.new(text: +'', reasoning: +'', calls: [], usage: {}, timings: {}, pieces: 0)
    started = clock
    # Servers may send something now and then to say that they are still there.
    Timeout.timeout(PATIENCE, Timeout::Error, "no answer in #{PATIENCE} seconds") do
      Net::HTTP.start(@uri.host, @uri.port, read_timeout: PATIENCE) do |http|
        http.request(request) { |response| receive(response, reply, started) }
      end
    end
    reply
  end

  def receive(response, reply, started)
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

  def add(reply, event, started)
    if (error = event['error'])
      raise "it answers: #{part_of(error, 'message') || error}"
    end
    reply.usage = event['usage'] || reply.usage
    reply.timings = event['timings'] || reply.timings
    choice = event.dig('choices', 0) or return
    reply.finish = choice['finish_reason'] || reply.finish
    delta = choice['delta'] || choice['message'] || {'content' => choice['text']}
    text, reasoning = delta.values_at('content', 'reasoning_content').map(&:to_s)
    unless text.empty? && reasoning.empty?
      reply.last = clock-started
      reply.first ||= reply.last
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
