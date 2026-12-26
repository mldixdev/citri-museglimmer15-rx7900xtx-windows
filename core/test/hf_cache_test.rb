require 'minitest/autorun'
require 'minitest/mock'
require 'digest'
require 'json'
require 'openssl'
require 'socket'
require 'tmpdir'
require 'webrick'
require_relative '../lib/citri/hf_cache'

class HFCacheTest < Minitest::Test
  COMMIT = 'a' * 40
  DATA = Random.new(1).bytes(300_000)

  SHA256 = Digest::SHA256.hexdigest(DATA)
  PIN = 'c' * 40

  # A Hub with one repository and one file. It can close the connection after a
  # given byte (each one at the next of @cuts), send a wrong byte, or a page,
  # be too busy to answer, or send only the whole file.
  def setup
    @dir = Dir.mktmpdir('citri-hf-')
    @requests = []
    @asked = []
    @cuts = []
    @busy = []
    @damage = @page = @whole = nil
    started = Queue.new
    @server = WEBrick::HTTPServer.new(Port: 0, BindAddress: '127.0.0.1', Logger: WEBrick::Log.new(File::NULL), AccessLog: [],
                                      StartCallback: -> { started << true })
    @server.mount_proc('/api/models/o/r/refs') { |req, res| @asked << req.path; res.body = JSON.generate(branches: [{name: 'main', targetCommit: COMMIT}]) }
    @server.mount_proc("/api/models/o/r/tree/#{COMMIT}") do |req, res|
      @asked << req.path
      res.body = JSON.generate([{type: 'file', path: 'sub/w.gguf', size: DATA.bytesize, oid: 'b' * 40,
                                 lfs: {oid: SHA256, size: DATA.bytesize}}])
    end
    [COMMIT, PIN].each do |commit|
      @server.mount_proc("/o/r/resolve/#{commit}/sub/w.gguf") do |req, res|
        @requests << req['range']
        raise WEBrick::HTTPStatus[@busy.shift] if @busy.any?
        first = @whole ? 0 : req['range'].to_s[/bytes=(\d+)-/, 1].to_i
        res.status = 206 if first.positive?
        res['content-range'] = "bytes #{first}-#{DATA.bytesize-1}/#{DATA.bytesize}" if first.positive?
        body = DATA.byteslice(first..)
        res['content-length'] = body.bytesize
        cut = @cuts.shift
        body = body.byteslice(0, cut-first) if cut
        body.setbyte(1000, body.getbyte(1000) ^ 1) if @damage
        res.body = body
        res.keep_alive = false
        if @page
          res.status = 200
          res['content-length'] = @page.bytesize
          res.body = @page
        end
      end
    end
    @thread = Thread.new { @server.start }
    started.pop # shutdown does nothing before
    @env = ENV.to_h
    ENV['HF_HUB_CACHE'] = @dir
    ENV['HF_ENDPOINT'] = "http://127.0.0.1:#{@server.config[:Port]}"
    ENV.delete('HF_HUB_OFFLINE')
    forget
  end

  # As a new process starts.
  def forget = %i[@commits @trees @offline @trusted].each { |name| Citri::HFCache.instance_variable_set(name, nil) }

  def teardown
    @server.shutdown
    @thread.join
    ENV.replace(@env)
    FileUtils.rm_rf(@dir)
  end

  def fetch = Citri::HFCache.fetch('o/r', 'sub/w.gguf')
  def fetch_pinned = Citri::HFCache.fetch('o/r', 'sub/w.gguf', commit: PIN, size: DATA.bytesize, sha256: SHA256)
  def repo = File.join(ENV['HF_HUB_CACHE'], 'models--o--r')
  def blob = File.join(repo, 'blobs', SHA256)
  def partial = blob + Citri::HFCache::PARTIAL
  def write(path, data) = FileUtils.mkdir_p(File.dirname(path)) && File.binwrite(path, data)
  def refused(&) = assert_raises(IOError) { Citri::HFCache.stub(:sleep, nil, &) }.message

  def test_download_stores_blob_snapshot_and_ref
    path = fetch
    assert_equal File.join(repo, 'snapshots', COMMIT, 'sub/w.gguf'), path
    assert_equal DATA, File.binread(path)
    # Windows lets only administrators and developers make symbolic links.
    assert_equal !Gem.win_platform?, File.symlink?(path)
    assert File.identical?(blob, path)
    assert_equal COMMIT, File.read(File.join(repo, 'refs', 'main'))
  end

  def test_cached_file_is_not_downloaded_again
    fetch
    forget
    fetch
    assert_equal [nil], @requests
  end

  def test_a_lost_connection_is_taken_up_again
    @cuts = [100_000, 200_000, 250_000]
    Citri::HFCache.stub(:sleep, nil) { assert_equal DATA, File.binread(fetch) }
    assert_equal [nil, 'bytes=100000-', 'bytes=200000-', 'bytes=250000-'], @requests
  end

  def test_interrupted_download_resumes
    @cuts = [100_000] * 10
    message = refused { fetch }
    assert_match(/0\.0 of 0\.0 GB are on disk/, message)
    assert_match(/start again/i, message)
    assert_equal 100_000, File.size(partial)
    @cuts, @requests = [], []
    assert_equal DATA, File.binread(fetch)
    assert_equal ['bytes=100000-'], @requests
  end

  def test_no_connection
    closed = Socket.new(:INET, :STREAM) # it has a port, so that no other program gets it, but does not listen
    closed.bind(Addrinfo.tcp('127.0.0.1', 0))
    ENV['HF_ENDPOINT'] = "http://127.0.0.1:#{closed.local_address.ip_port}"
    message = refused { fetch_pinned }
    assert_includes message, "127.0.0.1"
    assert_match(/start again/i, message)
    refute_includes message, "\n"
  ensure
    closed&.close
  end

  # A proxy's or a mirror's page, with a good answer's code.
  def test_a_page_instead_of_the_file_leaves_what_there_was
    write(partial, DATA.byteslice(0, 100_000))
    @page = '<html>Sign in</html>'
    assert_match(/another file/, refused { fetch_pinned })
    assert_equal 100_000, File.size(partial)
    @page = nil
    assert_equal DATA, File.binread(fetch_pinned)
    assert_equal 'bytes=100000-', @requests.last
  end

  def test_a_busy_server_is_asked_again
    write(partial, DATA.byteslice(0, 100_000))
    @busy = [503, 429]
    Citri::HFCache.stub(:sleep, nil) { assert_equal DATA, File.binread(fetch_pinned) }
    assert_equal ['bytes=100000-']*3, @requests
  end

  def test_a_server_that_stays_busy
    write(partial, DATA.byteslice(0, 100_000))
    @busy = [503]*10
    message = refused { fetch_pinned }
    assert_match(/503/, message)
    assert_match(/start again/i, message)
    assert_equal 100_000, File.size(partial)
  end

  # Some mirrors and proxies begin again at the first byte.
  def test_a_server_that_sends_only_the_whole_file_does_not_undo_what_came
    write(partial, DATA.byteslice(0, 100_000))
    @whole = true
    @cuts = [60_000]*10
    refused { fetch_pinned }
    assert_equal 100_000, File.size(partial)
    @cuts = [150_000]
    Citri::HFCache.stub(:sleep, nil) { assert_equal DATA, File.binread(fetch_pinned) }
  end

  # For models that are not pinned: the Hub's list of files.
  def test_a_list_that_does_not_come_is_one_line
    fetch
    forget
    @server.unmount("/api/models/o/r/tree/#{COMMIT}")
    File.delete(File.join(repo, 'snapshots', COMMIT, 'sub/w.gguf'))
    assert_match(/\A127\.0\.0\.1 answers 404/, assert_raises(IOError) { fetch }.message)
    forget
    @server.mount_proc("/api/models/o/r/tree/#{COMMIT}") { |_, res| res.body = '<html>Sign in</html>' }
    assert_match(/\A127\.0\.0\.1 .*sign-in page/, assert_raises(IOError) { fetch }.message)
  end

  def test_offline_uses_the_cache
    fetch
    forget
    ENV['HF_HUB_OFFLINE'] = '1'
    assert_equal DATA, File.binread(fetch)
    assert_raises(IOError) { Citri::HFCache.fetch('o/other', 'x.gguf') }
  end

  # exFAT, for one, has no links.
  def test_a_disk_without_links_keeps_the_file_in_the_snapshot
    skip unless Gem.win_platform?
    path = File.stub(:link, ->(*) { raise Errno::EINVAL }) { fetch }
    assert_equal DATA, File.binread(path)
    refute File.exist?(blob)
    forget
    fetch
    assert_equal 1, @requests.size
  end

  def test_a_pinned_file_needs_no_request_but_its_download
    path = fetch_pinned
    assert_equal File.join(repo, 'snapshots', PIN, 'sub/w.gguf'), path
    assert_equal DATA, File.binread(path)
    assert_empty @asked
  end

  def test_a_pinned_file_on_disk_works_offline
    fetch_pinned
    ENV['HF_HUB_OFFLINE'] = '1'
    assert_equal DATA, File.binread(fetch_pinned)
    assert_equal 1, @requests.size
  end

  def test_cached_asks_nobody
    look = -> { Citri::HFCache.cached('o/r', 'sub/w.gguf', commit: PIN, size: DATA.bytesize) }
    assert_nil look.call
    path = fetch_pinned
    assert_equal path, look.call
    assert_nil Citri::HFCache.cached('o/r', 'sub/w.gguf', commit: PIN, size: 1)
    assert_equal 1, @requests.size
  end

  def test_a_pinned_file_that_another_commit_brought_is_not_downloaded
    fetch
    assert_equal DATA, File.binread(fetch_pinned)
    assert_equal 1, @requests.size
  end

  def test_a_pinned_file_that_another_commit_brought_works_offline
    fetch
    ENV['HF_HUB_OFFLINE'] = '1'
    assert_equal DATA, File.binread(fetch_pinned)
  end

  # llama.cpp and huggingface_hub leave no blob where they cannot link to it.
  def test_a_file_that_is_only_in_another_snapshot_is_used
    skip unless Gem.win_platform?
    other = File.join(repo, 'snapshots', 'd' * 40, 'sub/w.gguf')
    write(other, DATA)
    ENV['HF_HUB_OFFLINE'] = '1'
    assert File.identical?(other, fetch_pinned)
    assert_empty @requests
  end

  def test_files_on_disk_with_a_wrong_byte_are_not_used
    wrong = DATA.dup.tap { |data| data.setbyte(5, data.getbyte(5) ^ 1) }
    other = File.join(repo, 'snapshots', 'd' * 40, 'sub/w.gguf')
    [blob, other].each { |path| write(path, wrong) }
    assert_equal DATA, File.binread(fetch_pinned)
    assert_equal wrong, File.binread(other)
  end

  def test_too_little_space_is_said_before_the_download
    Citri::HFCache.stub(:free_space, 10**9) do
      message = refused { fetch_pinned }
      assert_match(/1\.0 GB/, message)
      assert_includes message, 'HF_HOME'
    end
    assert_empty @requests
    refute File.exist?(partial)
  end

  # Several files that are downloaded one after the other.
  def test_the_space_for_all_the_files_that_are_missing
    files = {'sub/w.gguf' => {size: DATA.bytesize, sha256: SHA256}, 'big.gguf' => {size: 3*10**9, sha256: 'e' * 64}}
    room = ->(free) { Citri::HFCache.stub(:free_space, free) { Citri::HFCache.check_room('o/r', files) } }
    message = refused { room.call(3.9*10**9) }
    assert_match(/4\.0 GB/, message)
    assert_match(/3\.9 GB free/, message)
    assert_nil room.call(4.1*10**9)
    # What is there, or came in part, needs no room.
    fetch_pinned
    write(File.join(repo, 'blobs', "#{'e' * 64}#{Citri::HFCache::PARTIAL}"), '')
    File.truncate(File.join(repo, 'blobs', "#{'e' * 64}#{Citri::HFCache::PARTIAL}"), 0)
    assert_nil room.call(4*10**9)
    refute_nil(assert_raises(IOError) { room.call(4*10**9-1) })
  end

  def test_the_free_space_of_a_folder
    skip unless Gem.win_platform?
    folder = File.join(@dir, "Jos\u00e9 \u8a9e").tap { |dir| Dir.mkdir(dir) }
    assert_operator Citri::HFCache.free_space(folder), :>, 0
    assert_nil Citri::HFCache.free_space(File.join(@dir, 'not there'))
  end

  # A virus scanner, for one.
  def test_a_download_that_another_program_has_open
    rename, tries = File.method(:rename), 0
    busy = lambda do |from, to|
      raise Errno::EACCES if from == partial && (tries += 1) < 4
      rename.call(from, to)
    end
    File.stub(:rename, busy) { Citri::HFCache.stub(:sleep, nil) { assert_equal DATA, File.binread(fetch_pinned) } }
    File.delete(fetch_pinned, blob)
    File.stub(:rename, ->(*) { raise Errno::EACCES }) { assert_includes refused { fetch_pinned }, partial }
  end

  def test_a_damaged_download_is_refused_and_removed
    @damage = true
    [-> { fetch_pinned }, -> { fetch }].each do |download|
      assert_match(/damaged/, assert_raises(IOError, &download).message)
      assert_empty Dir[File.join(repo, 'blobs', '*')]
    end
    @damage = false
    assert_equal DATA, File.binread(fetch_pinned)
  end

  def test_a_pinned_file_that_lost_its_end_is_downloaded_again
    File.truncate(fetch_pinned, 1000)
    assert_equal DATA, File.binread(fetch_pinned)
  end

  def test_a_full_disk_says_so_and_goes_on_later
    disk = 100_000
    File.class_eval do
      alias_method :unlimited_write, :write
      define_method(:write) do |bytes|
        raise Errno::ENOSPC if path.end_with?(Citri::HFCache::PARTIAL) && size + bytes.bytesize > disk
        unlimited_write(bytes)
      end
    end
    message = refused { fetch_pinned }
    assert_includes message, partial
    assert_includes message, 'HF_HOME'
    disk = 10**9
    assert_equal DATA, File.binread(fetch_pinned)
    assert_match(/\Abytes=[1-9]/, @requests.last)
  ensure
    File.class_eval do
      alias_method :write, :unlimited_write
      remove_method :unlimited_write
    end
  end

  def test_a_folder_with_spaces_accents_and_an_ampersand
    ENV['HF_HUB_CACHE'] = File.join(@dir, 'José & co', 'ñandú')
    path = fetch_pinned
    assert_equal DATA, File.binread(path)
    assert path.start_with?(ENV['HF_HUB_CACHE'])
  end

  # A certificate that signs itself, for 127.0.0.1, and its key.
  def certificate
    key = OpenSSL::PKey::EC.generate('prime256v1')
    OpenSSL::X509::Certificate.new.then do |cert|
      cert.version, cert.serial, cert.public_key = 2, 1, key
      cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=citri test')
      cert.not_before, cert.not_after = Time.now-60, Time.now+3600
      make = OpenSSL::X509::ExtensionFactory.new(cert, cert)
      cert.add_extension(make.create_extension('basicConstraints', 'CA:TRUE', true))
      cert.add_extension(make.create_extension('subjectAltName', 'IP:127.0.0.1'))
      [cert.sign(key, 'SHA256'), key]
    end
  end

  # OpenSSL opens a file by its name in the PC's code page, which may lack
  # letters of the folder's name.
  def test_the_certificates_of_a_ruby_in_a_folder_with_any_name
    cert, key = certificate
    file = File.join(@dir, "\u6a21\u578b \u041f", 'cert.pem')
    FileUtils.mkdir_p(File.dirname(file))
    File.binwrite(file, cert.to_pem)
    context = OpenSSL::SSL::SSLContext.new
    context.cert, context.key = cert, key
    listener = TCPServer.new('127.0.0.1', 0)
    hub = OpenSSL::SSL::SSLServer.new(listener, context)
    thread = Thread.new do
      client = hub.accept
      client.readpartial(4096)
      client.write("HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n{\"a\": \"b\"}")
      client.close
    rescue OpenSSL::SSL::SSLError
      nil # it did not trust this one
    end
    ENV['HF_ENDPOINT'] = "https://127.0.0.1:#{listener.addr[1]}"
    Citri::HFCache.stub(:certificates_file, file) { assert_equal({'a' => 'b'}, Citri::HFCache.get_json('/')) }
  ensure
    thread&.kill
    listener&.close
  end

  # As curl and Git do.
  def test_a_proxy_for_https
    asked = []
    proxy = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new do
      client = proxy.accept
      asked << client.gets
      client.write("HTTP/1.1 403 Forbidden\r\n\r\n")
      client.close
    end
    ENV['HTTPS_PROXY'] = "http://127.0.0.1:#{proxy.addr[1]}"
    ENV['HF_ENDPOINT'] = 'https://hub.invalid'
    message = refused { fetch_pinned }
    assert_equal 1, asked.size # another try would not help
    assert_match(/\ACONNECT hub\.invalid:443/, asked.first)
    assert_match(/proxy.*403/, message)
  ensure
    thread&.kill
    proxy&.close
  end

  def proxy(value, **others)
    before = ENV.to_h
    others.merge(HTTPS_PROXY: value).each { |name, text| ENV[name.to_s] = text }
    Citri::HFCache.proxy(URI('https://hub.invalid/'))
  ensure
    ENV.replace(before)
  end

  # All that curl and Git understand.
  def test_the_ways_to_name_a_proxy
    {'http://proxy.corp:3128' => ['proxy.corp', 3128, nil, nil], 'proxy.corp:3128' => ['proxy.corp', 3128, nil, nil], '127.0.0.1:7890' => ['127.0.0.1', 7890, nil, nil],
     'localhost:3128/' => ['localhost', 3128, nil, nil], 'http://[::1]:3128' => ['::1', 3128, nil, nil], 'http://ana:p%40ss@proxy:8080' => ['proxy', 8080, 'ana', 'p@ss'],
     'http://user:100%@proxy:8080' => ['proxy', 8080, 'user', '100%'], 'CORP\ana:a#b@c:d@proxy:8080' => ['proxy', 8080, 'CORP\ana', 'a#b@c:d']}.each { |value, parts| assert_equal parts, proxy(value), value }
    assert_empty proxy('')
    assert_equal ['every', 81, nil, nil], proxy('', ALL_PROXY: 'every:81')
  end

  def test_the_hosts_without_a_proxy
    ['*', 'hub.invalid', 'other.org, .invalid'].each { |hosts| assert_empty proxy('proxy:8080', NO_PROXY: hosts), hosts }
    refute_empty proxy('proxy:8080', NO_PROXY: 'other.org')
  end

  # It says so without the password.
  def test_a_proxy_that_cannot_be_used
    ['socks5://proxy:1080', 'https://ana:secret@proxy:443', 'http://ana:secret@', 'http://ana:secret@proxy:port'].each do |value|
      message = assert_raises(IOError, value) { proxy(value) }.message
      assert_match(/HTTPS_PROXY/, message)
      refute_match(/secret|\n/, message)
    end
  end

  def test_an_endpoint_that_is_no_address
    ['hub.invalid', 'hub.invalid:8080', 'https://', 'ftp://hub.invalid', 'http://a b'].each do |value|
      ENV['HF_ENDPOINT'] = value
      assert_match(/HF_ENDPOINT[^\n]*https:/, assert_raises(IOError, value) { fetch_pinned }.message)
    end
  end
end
