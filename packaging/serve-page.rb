# Serves the chat page and the API's /health with an engine that does nothing,
# for check-package.ps1. Exits with 1 if either fails. CITRI_CORE_LIB: the
# package's core/lib (the environment keeps every character of its name).
$LOAD_PATH.unshift(ENV.fetch('CITRI_CORE_LIB'))
require 'net/http'
require 'citri/server'

class Idle
  include Citri::OpenAI
  def model_id = 'idle'
  def context_size = 1
end

port = TCPServer.open('127.0.0.1', 0) { |probe| probe.addr[1] }
Thread.new { Citri::Server.run(Idle.new, port: port) }
get = ->(path) { Net::HTTP.get_response('127.0.0.1', path, port) }
100.times do
  break if (TCPSocket.new('127.0.0.1', port).close; true)
rescue Errno::ECONNREFUSED
  sleep 0.1
end
page, health = get.call('/'), get.call('/health')
script = page.body[%r{(?:src|href)="\.?/?(_app/[^"]+\.js)"}, 1]
good = page.code == '200' && page.body.include?('<html') && health.body.include?('"ok"') && script && get.call("/#{script}").code == '200'
puts "page #{page.code}, #{page.body.bytesize} bytes, script #{script.inspect}; health #{health.code} #{health.body}" unless good
exit!(good ? 0 : 1)
