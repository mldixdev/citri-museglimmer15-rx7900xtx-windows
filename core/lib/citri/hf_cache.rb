require 'fileutils'
require 'json'
require 'net/http'
require 'openssl'
require 'pathname'
require 'uri'

module Citri
  # Files of Hugging Face model repositories, kept in the Hugging Face hub
  # cache as llama.cpp and huggingface_hub keep them, so either can reuse the
  # other's downloads. A file is fetched as of the commit main points to; the
  # commit is looked up on each call, and the last one seen is used when the
  # Hub cannot be reached. A caller may name the commit instead.
  #
  #   blobs/<content hash>                 the bytes, stored once
  #   snapshots/<commit>/<path> -> blob    each commit's view of the files (see link)
  #   refs/main                            the last commit main pointed to
  module HFCache
    PARTIAL = '.downloadInProgress'.freeze
    # A server that cannot answer now.
    Busy = Class.new(IOError)
    # What a connection that fails raises. A download goes on by itself until
    # it has failed this many times without a new byte.
    CONNECTION = [Busy, SocketError, EOFError, Timeout::Error, OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Net::ProtocolError, Errno::ECONNREFUSED,
                  Errno::ECONNRESET, Errno::ECONNABORTED, Errno::ETIMEDOUT, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::ENETDOWN, Errno::EPIPE].freeze
    ATTEMPTS = 4
    # A proxy as curl and Git take it: its scheme, a name and password, address
    # and port.
    PROXY = %r{\A(?:(\w+)://)?(?:([^:]*)(?::(.*))?@)?(\[[^\[\]]+\]|[^\[\]:/@\s]+)(?::(\d+))?/?\z}
    # Disk space that a download leaves, for the rest of the system.
    SPARE = 10**9

    module_function

    # A mirror, named as llama.cpp names it (MODEL_ENDPOINT, else HF_ENDPOINT).
    def endpoint
      name = %w[MODEL_ENDPOINT HF_ENDPOINT].find { |key| ENV[key].to_s != '' } or return 'https://huggingface.co/'
      raise IOError, "#{name} is no address: it has to look like https://huggingface.co" unless ENV[name].match?(%r{\Ahttps?://[^\s/]\S*\z}i)
      ENV[name].chomp('/') + '/'
    end

    def root
      if (dir = ENV['HF_HUB_CACHE'] || ENV['HUGGINGFACE_HUB_CACHE']).to_s != '' then dir
      elsif ENV['HF_HOME'].to_s != '' then File.join(ENV['HF_HOME'], 'hub')
      elsif ENV['XDG_CACHE_HOME'].to_s != '' then File.join(ENV['XDG_CACHE_HOME'], 'huggingface', 'hub')
      else File.join(Dir.home, '.cache', 'huggingface', 'hub')
      end
    end

    # The local path of +path+ in +repo+ ("owner/name"), downloaded if needed.
    # With a commit and the file's size and SHA-256 there, nothing but the
    # file itself is asked for.
    def fetch(repo, path, commit: nil, size: nil, sha256: nil)
      dir = directory(repo, path)
      commit ||= self.commit(repo, dir)
      final = File.join(dir, 'snapshots', commit, path)
      return final if whole?(final, size)
      unless size && sha256
        online!(repo, path)
        entry = tree(repo, commit).find { |f| f['path'] == path } or raise ArgumentError, "#{repo} has no #{path}"
        size, sha256 = entry.fetch('size'), entry.dig('lfs', 'oid')
      end
      oid = sha256 || entry.fetch('oid')
      blob = File.join(dir, 'blobs', oid)
      lock(dir, oid, path) do
        next if whole?(final, size)
        unless (whole?(blob, size) && right?(blob, sha256, path)) || adopt(dir, path, blob, size, sha256)
          online!(repo, path)
          download("#{endpoint}#{repo}/resolve/#{commit}/#{path}", blob, size, path, sha256)
        end
        link(blob, final)
      end
      final
    end

    # Its local path if it is there, without asking the Hub.
    def cached(repo, path, commit:, size: nil)
      final = File.join(directory(repo, path), 'snapshots', commit, path)
      final if whole?(final, size)
    end

    def directory(repo, path)
      raise ArgumentError, "invalid repository: #{repo}" unless repo.match?(%r{\A[\w.-]+/[\w.-]+\z})
      raise ArgumentError, "invalid path: #{path}" if path.split('/').any? { |p| ['', '.', '..'].include?(p) }
      File.join(root, "models--#{repo.sub('/', '--')}")
    end

    def whole?(file, size) = File.exist?(file) && (!size || File.size(file) == size)

    # Whether a file's bytes are the right ones; it is deleted if not. Neither
    # the connection nor the disk says when it changes a bit, and what other
    # tools downloaded may not have been checked.
    def right?(file, sha256, name)
      return true unless sha256
      warn "citri: checking #{name}"
      return true if OpenSSL::Digest::SHA256.file(file).hexdigest == sha256
      File.delete(file)
      false
    end

    # Makes the blob from another commit's snapshot: where Windows has no
    # symbolic links, other tools may keep a file only there.
    def adopt(dir, path, blob, size, sha256)
      return false unless sha256
      snapshots = File.join(dir, 'snapshots')
      Dir.glob(File.join('*', path), base: snapshots).any? do |name|
        other = File.join(snapshots, name)
        next unless whole?(other, size)
        FileUtils.mkdir_p(File.dirname(blob))
        FileUtils.rm_f(blob)
        File.link(other, blob)
        right?(blob, sha256, path)
      rescue SystemCallError # no links on this disk
        false
      end
    end

    # Symbolic links, as the other tools make them. Windows keeps those for
    # administrators and developers: there, a hard link, or on a disk without
    # links the file itself, which then has no blob.
    def link(blob, final)
      FileUtils.mkdir_p(File.dirname(final))
      FileUtils.rm_f(final)
      return File.symlink(relative(blob, File.dirname(final)), final) unless Gem.win_platform?
      begin
        File.link(blob, final)
      rescue SystemCallError
        File.rename(blob, final)
      end
    end

    # The commit main points to now, or the last one seen when offline.
    def commit(repo, dir)
      (@commits ||= {})[repo] ||= resolve(repo, dir)
    end

    def resolve(repo, dir)
      ref = File.join(dir, 'refs', 'main')
      unless offline?
        begin
          main = get_json("api/models/#{repo}/refs").fetch('branches').find { |b| b['name'] == 'main' }
          commit = main&.fetch('targetCommit')
          if commit&.match?(/\A\h{40}\z/)
            FileUtils.mkdir_p(File.dirname(ref))
            written = "#{ref}.#{Process.pid}.tmp"
            File.write(written, commit)
            move(written, ref)
            return commit
          end
        rescue SystemCallError, IOError, KeyError => e
          warn "citri: #{e.message}; using the Hugging Face cache"
          @offline = true
        end
      end
      commit = File.read(ref).strip if File.file?(ref)
      raise IOError, "#{repo} is not in the Hugging Face cache, and the Hub is unreachable" unless commit&.match?(/\A\h{40}\z/)
      commit
    end

    def offline? = @offline || ENV['HF_HUB_OFFLINE'].to_s.match?(/\A(1|true|yes|on)\z/i)

    def online!(repo, path)
      raise IOError, "#{repo}/#{path} is not in the Hugging Face cache, and the Hub is unreachable" if offline?
    end

    def tree(repo, commit)
      (@trees ||= {})[[repo, commit]] ||= get_json("api/models/#{repo}/tree/#{commit}?recursive=true")
    end

    def get_json(path)
      uri = URI("#{endpoint}#{path}")
      response = request(uri)
      raise IOError, "#{uri.host} answers #{response.code} for #{path}" unless response.is_a?(Net::HTTPSuccess)
      JSON.parse(response.body)
    rescue *CONNECTION => e
      raise IOError, "cannot reach #{uri.host} (#{e.message})"
    rescue JSON::ParserError
      raise IOError, "#{uri.host} does not answer as the Hugging Face Hub. Perhaps a proxy or a sign-in page answers in its place"
    end

    # HF_TOKEN goes only to the Hub; the signed CDN links it redirects to
    # carry their own authorization.
    def headers(uri)
      token = ENV['HF_TOKEN'].to_s
      token.empty? || uri.host != URI(endpoint).host ? {} : {'authorization' => "Bearer #{token}"}
    end

    # The certificates that Ruby for Windows comes with.
    def certificates_file = File.join(RbConfig::CONFIG['rubylibdir'], 'etc/ssl/cert.pem')

    # Those that OpenSSL knows, and that file's: OpenSSL opens a file by its name
    # in the PC's code page, which may lack letters of the folder's name.
    def trusted
      @trusted ||= OpenSSL::X509::Store.new.tap do |store|
        store.set_default_paths
        OpenSSL::X509::Certificate.load(File.binread(certificates_file)).each { |certificate| store.add_cert(certificate) } if File.file?(certificates_file)
      end
    end

    # The address, port, name and password of the proxy for a URL, or nothing.
    # Net::HTTP itself uses http_proxy only, and a URI has to have a scheme.
    def proxy(uri)
      value = ->(name) { [name, name.upcase].map { |key| ENV[key].to_s.strip }.find { |text| text != '' } }
      name = ["#{uri.scheme}_proxy", 'all_proxy'].find(&value) or return []
      none = value.call('no_proxy').to_s
      return [] if none == '*' || !uri.find_proxy("#{uri.scheme}_proxy" => 'http://proxy', 'no_proxy' => none)
      scheme, user, password, host, port = PROXY.match(value.call(name))&.captures
      raise IOError, "#{name.upcase} is no proxy that this can use: it has to look like http://proxy:8080" unless host && [nil, 'http'].include?(scheme&.downcase)
      [host.delete('[]'), (port || 1080).to_i, *[user, password].map { |part| part&.b&.gsub(/%(\h\h)/) { $1.hex.chr } }]
    end

    def request(uri, extra = {}, &stream)
      5.times do
        location = nil
        # Without an address, no proxy at all.
        address, port, user, password = proxy(uri)
        Net::HTTP.start(uri.host, uri.port, address, port, user, password, use_ssl: uri.scheme == 'https', cert_store: trusted) do |http|
          http.ignore_eof = false # a body that ends early is an error
          http.request(Net::HTTP::Get.new(uri, headers(uri).merge(extra))) do |response|
            if response.is_a?(Net::HTTPRedirection)
              location = response['location']
            else
              stream ? stream.call(response) : response.read_body
              return response
            end
          end
        end
        uri = URI.join(uri.to_s, location)
      end
      raise IOError, "too many redirects for #{uri}"
    rescue Net::HTTPClientException => e # from a proxy: the Hub's answers go to the block
      raise IOError, "the proxy does not let the connection to #{uri.host} through (#{e.message})"
    end

    # Downloads into a partial file next to the blob; an interrupted download
    # resumes from it.
    def download(url, blob, size, name, sha256)
      partial = blob + PARTIAL
      FileUtils.mkdir_p(File.dirname(blob))
      failures = 0
      while (done = size_on_disk(partial, size)) < size
        check_space(File.dirname(partial), size-done, name)
        begin
          receive(url, partial, done, size, name)
        rescue *CONNECTION => e
          now = size_on_disk(partial, size)
          failures = now > done ? 1 : failures+1
          if failures == ATTEMPTS
            raise IOError, format('cannot download %s from %s: %s. %.1f of %.1f GB are on disk; start again to go on from there',
                                  name, URI(url).host, e.message, now / 1e9, size / 1e9)
          end
          warn "citri: the connection failed (#{e.message}); trying again"
          sleep 2**failures
        end
      end
      unless right?(partial, sha256, name)
        raise IOError, "#{name}: the download was damaged (its SHA-256 is another) and is deleted; start again to download it anew"
      end
      move(partial, blob)
    end

    def size_on_disk(partial, size)
      done = File.size?(partial) || 0
      done > size ? 0 : done
    end

    # Whether the disk has room for what is still to come of several files,
    # before the first one is downloaded: {path => {size:, sha256:}}.
    def check_room(repo, files)
      missing = files.sum do |path, pin|
        dir, size = directory(repo, path), pin.fetch(:size)
        blob, snapshots = File.join(dir, 'blobs', pin.fetch(:sha256)), File.join(dir, 'snapshots')
        there = [blob] + Dir.glob(File.join('*', path), base: snapshots).map { |name| File.join(snapshots, name) }
        there.any? { |file| whole?(file, size) } ? 0 : size-size_on_disk(blob+PARTIAL, size)
      end
      check_space(root, missing, repo) if missing.positive?
    end

    def check_space(dir, bytes, name)
      dir = File.dirname(dir) until File.directory?(dir) || dir == File.dirname(dir) # it may be still to be made
      free = free_space(dir)
      return if free.nil? || free >= bytes+SPARE
      raise IOError, format('%s needs %.1f GB on the disk of %s, which has %.1f GB free. Free some space, or set HF_HOME to a folder on another disk',
                            name, (bytes+SPARE) / 1e9, root, free / 1e9)
    end

    # The bytes that may still be written to the disk of a folder, or nil
    # where this does not know how to ask.
    def free_space(dir)
      return unless Gem.win_platform?
      require 'fiddle'
      ask = Fiddle::Function.new(Fiddle.dlopen('kernel32')['GetDiskFreeSpaceExW'], [Fiddle::TYPE_VOIDP]*4, Fiddle::TYPE_INT)
      free = "\0"*8
      free.unpack1('Q') unless ask.call("#{dir}\0".encode('UTF-16LE'), free, nil, nil).zero?
    end

    # Renames a file, waiting for a program that has it open, such as a virus
    # scanner.
    def move(from, to)
      tries = 0
      begin
        File.rename(from, to)
      rescue Errno::EACCES
        raise IOError, "another program has #{from} open; start again when it has finished" if (tries += 1) == 20
        sleep 0.5
        retry
      end
    end

    def receive(url, partial, done, size, name)
      extra = {'accept-encoding' => 'identity'}
      extra['range'] = "bytes=#{done}-" if done.positive?
      reported = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      request(URI(url), extra) do |response|
        code = response.code.to_i
        raise Busy, "#{URI(url).host} answers #{code}" if [408, 429].include?(code) || code >= 500
        raise IOError, "#{URI(url).host} answers #{code} for #{name}" unless response.is_a?(Net::HTTPSuccess)
        resumed = response.is_a?(Net::HTTPPartialContent)
        total = resumed ? response['content-range'].to_s[%r{/(\d+)\z}, 1]&.to_i : response.content_length
        unless total == size
          raise IOError, "#{URI(url).host} sent another file (#{total || 'some'} bytes) instead of #{name} (#{size} bytes). " \
                         'Perhaps a proxy or a sign-in page answers in its place'
        end
        # A server without ranges sends again what is there.
        again = resumed ? 0 : done
        File.open(partial, done.zero? ? 'wb' : 'ab') do |io|
          response.read_body do |chunk|
            chunk, again = chunk.byteslice(again..).to_s, [again-chunk.bytesize, 0].max if again.positive?
            io.write(chunk)
            done += chunk.bytesize
            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            next if now - reported < 2 && done < size
            reported = now
            $stderr.printf("\rcitri: downloading %s: %.1f / %.1f GB", name, done / 1e9, size / 1e9)
          end
          io.fsync
        end
      ensure
        $stderr.puts
      end
    rescue Errno::ENOSPC
      raise IOError, format('the disk is full: %s needs %.1f GB more. Free some space and start again to go on with %s, ' \
                            'or delete that file and set HF_HOME to a folder on another disk', name, (size - File.size(partial)) / 1e9, partial)
    end

    # The lock file huggingface_hub and llama.cpp also take for a blob.
    def lock(dir, oid, name)
      path = File.join(File.dirname(dir), '.locks', File.basename(dir), "#{oid}.lock")
      FileUtils.mkdir_p(File.dirname(path))
      File.open(path, File::RDWR | File::CREAT, 0o644) do |io|
        unless io.flock(File::LOCK_EX | File::LOCK_NB)
          warn "citri: another program is downloading #{name}; waiting for it"
          io.flock(File::LOCK_EX)
        end
        yield
      end
    end

    def relative(target, from)
      Pathname(target).relative_path_from(Pathname(from)).to_s
    end
  end
end
