require 'minitest/autorun'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'stringio'
require 'tmpdir'
require 'webrick'
require_relative '../checks/server'
require_relative 'pretend_server'

# checks/server.rb must pass a server that is well, whatever the model's words,
# and none that is not.
class ServerChecksTest < Minitest::Test
  parallelize_me!

  # Runs parts of the checks with a server that the block may spoil.
  def checks(*parts, **options)
    server = PretendServer.new(**options)
    yield server if block_given?
    output = StringIO.new
    good = Checks.new(ChatServer.new(server.address), output).run(*parts)
    [good, output.string]
  ensure
    server&.stop
  end

  def program(*arguments) = Open3.capture2e(RbConfig.ruby, File.expand_path('../checks/server.rb', __dir__), *arguments)

  # The names of the checks that failed.
  def failed(output) = output.scan(/^FAIL  (.*?)(?:  \(|$)/).flatten

  def test_a_server_that_is_well
    server = PretendServer.new
    output, status = program(server.address)
    assert_equal 0, status.exitstatus, output
    assert_empty failed(output)
    refute_match(/^skip/, output)
    assert_match(/^(\d+) of \1 checks passed$/, output)
  ensure
    server.stop
  end

  def test_the_end_of_the_context
    server = PretendServer.new(context: 4096)
    output, status = program(server.address.delete_prefix('http://'), '--context-end')
    assert_equal 0, status.exitstatus, output
    assert_match(/4096 of 4096/, output)
    refute_match(/^FAIL|^skip/, output)
  ensure
    server.stop
  end

  # Another seed may find the words: then the server is well.
  def test_a_wrong_word_in_the_first_try
    [/VERSION.txt/, /current time/, /Search the folder/, /I have read/, /17 × 23/].each do |question|
      good, output = checks(:agent) { |server| server.change(question) { |reply, times| reply.update(text: +'Hm.', calls: [], finish: 'stop') if times == 1 } }
      assert good, output
    end
  end

  def test_a_wrong_word_in_every_try
    {/current time/ => [:agent, "it uses the tool's result"], /my dog called/ => [:conversation, 'it remembers a name'],
     /number plus one/ => [:cancelled, 'cancelling a new message keeps the conversation'], /First image/ => [:images, 'two images in one message'],
     /from 1 to 40/ => [:settings, 'temperature 0'], /Copy this file/ => [:copy, 'it copies a file exactly']}.each do |question, (part, name)|
      good, output = checks(part) { |server| server.change(question) { |reply, _| reply[:text] = +'Hm.' } }
      refute good, output
      assert_equal [name], failed(output), output
    end
  end

  # A model may write "1 L" for "1 l", and miss a letter of the small print.
  def test_small_print
    good, output = checks(:images) { |server| server.change(/both tables/) { |reply, _| reply[:text] = reply[:text].sub('1 l', '1 L').sub('Lentil', 'Lentils').sub('88.30', '88.80') } }
    assert good, output
    good, output = checks(:images) { |server| server.change(/both tables/) { |reply, _| reply[:text] = reply[:text].lines.first(6).join } }
    refute good
    assert_equal ['small print in an image'], failed(output), output
  end

  def test_the_wrong_line_of_a_screenshot
    good, output = checks(:images) { |server| server.change(/Which test failed/) { |reply, _| reply[:text] = reply[:text].sub('line 6', 'line 3') } }
    refute good
    assert_equal ['a screenshot of code'], failed(output), output
  end

  def test_an_answer_all_at_the_end
    good, output = checks(:agent) { |server| server.change(/VERSION.txt/) { |reply, _| reply.update(wait: 0, before: 0.3) } }
    refute good
    assert_equal ['an answer comes in pieces'], failed(output), output
  end

  def test_a_server_that_keeps_nothing
    good, output = checks(:agent, :conversation, :cancelled, :images, keeps: 0)
    refute good
    assert_equal ['each turn reads only what is new', 'back in the first of three conversations it reads only what is new',
                  'a new chat reads only what follows the same instructions', 'each turn reads only what is new', 'and what was read is still there',
                  'what was read of it is kept', 'and most of what was read of it', 'which does not read the image again'], failed(output), output
  end

  def test_a_server_that_reads_the_same_instructions_again
    good, output = checks(:agent, instructions: false)
    refute good
    assert_equal ['a new chat reads only what follows the same instructions'], failed(output), output
  end

  # As it does when it was told to.
  def test_a_server_that_keeps_two_conversations
    good, output = checks(:agent, keeps: 2)
    refute good
    assert_equal ['back in the first of three conversations it reads only what is new'], failed(output), output
    assert_match(/^FAIL .*--cache-sessions/, output)
  end

  def test_a_server_that_ignores_penalties
    good, output = checks(:settings) { |server| server.change(/one, two, three/) { |reply, _| reply[:text] = 'one, two, three, '*9 } }
    refute good
    assert_equal ['a penalty keeps it from repeating'], failed(output), output
  end

  # As one that loads the model again for each change.
  def test_a_server_that_waits_for_other_settings
    good, output = checks(:settings) { |server| server.change(/from 1 to 40/) { |reply, times| reply[:before] = 3.1 if times == 2 } }
    refute good
    assert_equal ['other settings do not make it wait'], failed(output), output
  end

  def test_an_answer_that_ends_before_the_context
    good, output = checks(:context_end, context: 4096) do |server|
      server.change(/one, two, three|Copy this file/) { |reply, _| reply.update(finish: 'stop') if reply[:text].size > 4000 }
    end
    refute good
    assert_equal ['text that repeats fills the context']*2+['a copy for which there is no room'], failed(output), output
  end

  def test_what_it_has_no_room_for_is_skipped
    {16_384 => ["an agent's session", 'a conversation that is cut and goes on', 'a long prompt that is cancelled'], 32_768 => ['a long prompt that is cancelled']}.each do |context, skipped|
      good, output = checks(:agent, :conversation, :cancelled, :copy, context: context)
      assert good, output
      assert_equal skipped, output.scan(/^skip  (.*?)  \(/).flatten
    end
  end

  def test_a_server_without_images
    good, output = checks(:images, vision: false)
    assert good, output
    assert_match(/^skip  images/, output)
  end

  # Not every server says what it has.
  def test_a_server_that_says_nothing_of_itself
    [[], {}, {default_generation_settings: 3}, {default_generation_settings: {n_ctx: 'many'}, modalities: nil}].each do |props|
      good, output = checks(:settings, :images, props: props)
      assert good, output
      refute_match(/^skip/, output)
    end
  end

  def test_a_server_that_does_nothing_fails_every_check
    {[] => 262_144, ['--context-end'] => 4096}.each do |options, context|
      with_answers('/' => "data: [DONE]\n\n", '/props' => %({"default_generation_settings":{"n_ctx":#{context}}})) do |address|
        output, status = program(address, *options)
        assert_equal 1, status.exitstatus, output
        refute_match(/^ok|^skip/, output)
        assert_match(/^FAIL/, output)
        assert_match(/^0 of \d+ checks passed$/, output)
        refute_match(/^\s+from /, output)
      end
    end
  end

  def with_answers(answers)
    started = Queue.new
    server = WEBrick::HTTPServer.new(Port: 0, BindAddress: '127.0.0.1', Logger: WEBrick::Log.new(File::NULL), AccessLog: [], StartCallback: -> { started << true })
    answers.each { |path, body| server.mount_proc(path) { |_, res| res.body = body } }
    thread = Thread.new { server.start }
    started.pop
    yield "http://127.0.0.1:#{server.config[:Port]}"
  ensure
    server.shutdown
    thread.join
  end

  def test_addresses
    {'9000' => 'http://127.0.0.1:9000', '192.168.1.5:8080' => 'http://192.168.1.5:8080', 'http://localhost:8080' => 'http://localhost:8080',
     'localhost:8080' => 'http://localhost:8080', 'localhost' => 'http://localhost'}.each { |given, meant| assert_equal URI(meant), ChatServer.address(given) }
    ['', 'http://', 'ftp://a:1', 'a b'].each { |given| assert_raises(ArgumentError, given) { ChatServer.address(given) } }
  end

  # One line says it, not where in the program it was.
  # A port where nothing listens, and that no other program gets meanwhile.
  def closed_port
    socket = Socket.new(:INET, :STREAM)
    socket.bind(Addrinfo.tcp('127.0.0.1', 0))
    yield socket.local_address.ip_port
  ensure
    socket&.close
  end

  def test_it_says_what_it_takes_and_which_server_it_checks
    output, status = program('--help')
    assert_equal 0, status.exitstatus, output
    assert_match(/8080.*--context-end/m, output)
    server = PretendServer.new(context: 4096)
    assert_match(/\Achecking #{server.address}\n/, program(server.address).first)
  ensure
    server&.stop
  end

  def test_no_server = closed_port { |port| no_server(port) }

  def no_server(port)
    output, status = program(port.to_s)
    assert_equal 1, status.exitstatus
    assert_match(/\Ano server at http:\/\/127\.0\.0\.1:#{port}: .*\n\z/, output)
    output, status = program('a b')
    assert_equal 1, status.exitstatus
    assert_match(/\Aa b is no address: .*\n\z/, output)
  end

  def test_something_else_that_listens
    ['', "SSH-2.0-OpenSSH\r\n"].each do |greeting|
      TCPServer.open('127.0.0.1', 0) do |server|
        thread = Thread.new { loop { server.accept.then { |client| client.gets; client.write(greeting); client.close } } }
        output, status = program(server.addr[1].to_s)
        assert_equal 1, status.exitstatus
        assert_match(/\Ano server at .*\n\z/, output)
      ensure
        thread.kill
      end
    end
  end

  # On Windows, Ruby takes a script's name in the console's code page, which may
  # lack letters of its folder's, and then does not find what the script
  # requires. check.cmd of the package calls this.
  def test_all_three_in_a_folder_with_any_name = closed_port { |port| all_three(port) }

  def all_three(port)
    Dir.mktmpdir do |tmp|
      dir = File.join(tmp, "Jos\u00e9 \u6a21\u578b")
      FileUtils.mkdir_p(dir)
      FileUtils.cp_r(%w[checks benchmarks lib].map { |name| File.expand_path("../#{name}", __dir__) }, dir)
      [[], %w[soak], ['speed', '--text', "#{dir}/lib"]].each do |name, *options|
        output, status = Open3.capture2e(RbConfig.ruby, '-I', "#{dir}/checks", '-r', 'run', '-e', 'run_check(ARGV)', '--', *name, port.to_s, *options)
        assert_equal 1, status.exitstatus, output
        assert_match(/\Ano server at http:\/\/127\.0\.0\.1:#{port}: .*\n\z/, output)
      end
    end
  end
end
