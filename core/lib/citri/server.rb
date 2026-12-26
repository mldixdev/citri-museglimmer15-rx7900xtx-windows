require 'ipaddr'
require 'rack'
require 'rackup'
require_relative 'open_ai'

module Citri
  # Serves an engine over HTTP, with the llama.cpp chat UI at /.
  module Server
    ROOT = File.expand_path('../..', __dir__)
    UI_DIRS = %w[../deps/llama.cpp/ui/apps/chat/dist build/citri-ui/dist].map { |p| File.join(ROOT, p) }.freeze
    MIME_TYPES = {'.webmanifest' => 'application/manifest+json', '.mjs' => 'application/javascript', '.wasm' => 'application/wasm'}.freeze

    def self.ui_dir
      UI_DIRS.find { |dir| File.file?(File.join(dir, 'index.html')) } or
        raise ArgumentError, 'Build the llama.cpp chat UI with rake chat_ui'
    end

    def self.loopback?(host)
      return true if /\Alocalhost\.?\z/i.match?(host)
      IPAddr.new(host).native.loopback?
    rescue IPAddr::InvalidAddressError
      false
    end

    # Check the original Host before dispatching to either the API or the UI.
    # Never resolve a client-supplied name or trust a forwarded host here.
    def self.local_authority?(value)
      match = /\A(?:([0-9.]+|localhost\.?)|\[([0-9a-f]*:[0-9a-f:.]*)\])(?::([0-9]{1,5}))?\z/i.match(value.to_s.b)
      return false unless match
      name, ipv6, port = match.captures
      (!port || port.to_i.between?(1, 65535)) && loopback?(name || ipv6)
    end

    # Why a request to a loopback listener was refused, for the client and the log.
    def self.refused_host(value)
      request = value ? "Host #{value.to_s[0, 200].inspect}" : 'A request without Host'
      "#{request} refused: this server answers only requests sent to \"http://localhost\" or loopback addresses, " \
        'e.g., "http://127.0.0.1"'
    end

    # Requests under the API prefixes go to the engine; the rest are UI files.
    def self.app(engine, ui = ui_dir, host: nil)
      files = Rack::Files.new(ui)
      local = host && loopback?(host)
      lambda do |env|
        if local && !local_authority?(env['HTTP_HOST'])
          message = refused_host(env['HTTP_HOST'])
          warn "citri: #{message}"
          next [400, {'content-type' => 'text/plain'}, ["#{message}\n"]]
        end
        path = env['PATH_INFO'].to_s
        # Rack does not give the connection, which WEBrick keeps in its thread.
        env[OpenAI::CLIENT] = Thread.current[:WEBrickSocket]
        next engine.call(env) if OpenAI::ROUTES.any? { |prefix| path == prefix || path.start_with?("#{prefix}/") }
        env = env.merge('PATH_INFO' => "#{path}index.html") if path.end_with?('/')
        status, headers, body = files.call(env)
        type = MIME_TYPES[File.extname(env['PATH_INFO'])]
        headers = headers.merge('content-type' => type) if type && status == 200
        [status, headers, body]
      end
    end

    # Where this PC finds what listens at all of its addresses.
    LOCAL = {'0.0.0.0' => '127.0.0.1', '::' => '::1'}.freeze

    # What would keep the server from starting, before an engine loads. Windows
    # gives a program all addresses also when another one has the port at one of
    # them, and that one would answer the browser. That one comes first: for all
    # addresses, Windows' firewall asks.
    def self.check(host, port)
      [LOCAL[host], host].compact.each { |address| TCPServer.new(address, port).close }
      ui_dir
    rescue Errno::EADDRINUSE
      raise ArgumentError, "port #{port} is in use by another program; close it or choose another port, for example --listen 9000"
    rescue Errno::EACCES
      raise ArgumentError, "Windows keeps port #{port} for itself; choose another one, for example --listen 9000"
    rescue SocketError, Errno::EADDRNOTAVAIL => e
      raise ArgumentError, "cannot listen on #{host}:#{port}: #{e.message.scrub.strip}"
    end

    # What to know about a server that others can reach.
    def self.warning(host, port)
      "port #{port} is open to other devices, as far as Windows' firewall lets them in, and there is no password" unless loopback?(host)
    end

    # Where this PC finds the chat. Windows does not connect to the addresses
    # that stand for all of its own.
    def self.url(host, port)
      host = LOCAL.fetch(host, host)
      "http://#{host.include?(':') ? "[#{host}]" : host}:#{port}/"
    end

    # In the default browser.
    def self.show(url)
      Process.detach(spawn(*(Gem.win_platform? ? ['cmd', '/c', 'start', '', url] : ['xdg-open', url])))
    rescue SystemCallError => e
      warn "citri: cannot open the browser: #{e.message}"
    end

    def self.run(engine, host: '127.0.0.1', port: 8080, open: false)
      app = app(engine, host: host)
      # WEBrick's own listener sets SO_REUSEADDR. On Windows, that binds a port
      # that another program already serves, and the other program keeps
      # receiving the requests. TCPServer.new fails with EADDRINUSE instead.
      exclusive = Gem.win_platform?
      Rackup::Handler::WEBrick.run(app, Host: host, Port: port, AccessLog: [], DoNotListen: exclusive) do |server|
        server.listeners << TCPServer.new(host, port) if exclusive
        %w[INT TERM].each { |signal| trap(signal) { server.shutdown } }
        warn "Citri chat UI at #{url(host, port)}"
        (text = warning(host, port)) && warn("citri: #{text}")
        show(url(host, port)) if open
      end
    end
  end
end
