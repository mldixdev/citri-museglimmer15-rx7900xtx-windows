require 'minitest/autorun'
require 'minitest/mock'
require 'digest'
require 'json'
require 'tmpdir'
require 'webrick'
require_relative '../lib/citri/hf_cache'

class HFCacheTest < Minitest::Test
  COMMIT = 'a' * 40
  DATA = Random.new(1).bytes(300_000)

  SHA256 = Digest::SHA256.hexdigest(DATA)
  PIN = 'c' * 40

  # A Hub with one repository and one file. It can stop sending after a given
  # byte, as an interrupted download does, or send a wrong byte.
  def setup
    @dir = Dir.mktmpdir('citri-hf-')
    @requests = []
    @asked = []
    @cut = @damage = nil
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
        first = req['range'].to_s[/bytes=(\d+)-/, 1].to_i
        res.status = 206 if first.positive?
        body = DATA.byteslice(first..)
        body = body.byteslice(0, @cut - first) if @cut
        body.setbyte(1000, body.getbyte(1000) ^ 1) if @damage
        res.body = body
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
  def forget = %i[@commits @trees @offline].each { |name| Citri::HFCache.instance_variable_set(name, nil) }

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

  def test_interrupted_download_resumes
    @cut = 100_000
    assert_raises(IOError) { fetch }
    partial = Dir[File.join(@dir, 'models--o--r', 'blobs', '*' + Citri::HFCache::PARTIAL)]
    assert_equal [100_000], partial.map { |f| File.size(f) }
    @cut = nil
    assert_equal DATA, File.binread(fetch)
    assert_equal [nil, 'bytes=100000-'], @requests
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
    message = assert_raises(IOError) { fetch_pinned }.message
    assert_includes message, @dir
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
end
