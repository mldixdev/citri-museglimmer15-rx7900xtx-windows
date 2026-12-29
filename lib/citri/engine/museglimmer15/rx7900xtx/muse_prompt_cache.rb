require 'digest'
require_relative 'base'
require_relative 'core'
require_relative 'muse_glimmer'
require_relative 'muse_sampling'
require_relative 'muse_speculative'
require_relative 'shared_region'

class Citri::Engine::MuseGlimmer15::RX7900XTX
  # The prompt cache for Muse Glimmer: the target (MuseVerifier) and, with a
  # drafter, DFlash2 decoding. Sessions, parking and checkpoints are the
  # core's; a checkpoint holds the sliding-window rings of the target and the
  # drafter's K/V rings.
  class MusePromptCache < Citri::PromptCache

    # The graphs of a capacity: the verifier's layer groups, its output head
    # and the drafter, split for a shared region when share.
    Build = Struct.new(:capacity, :share, :body, :head, :drafter) do
      # The device memory they take: with a shared region, the arenas' own
      # memory, the region and the drafter's feature rings.
      def bytes
        total = body.sum(&:arena_bytes) + head.arena_bytes
        return total + (drafter ? drafter.arena_bytes : 0) unless share
        total + SharedRegion.extra_bytes(body, drafter) + drafter.ring_bytes
      end
    end

    def self.build(model, draft_model, capacity, share: false)
      taps = draft_model ? draft_model.metadata.fetch('dflash.target_layers') : []
      body = MuseVerifierGraph.body(model, capacity, taps: taps, batch: MuseGlimmer::RING_SLACK, split_temporaries: share)
      head = MuseVerifierGraph.head(model, capacity)
      drafter = MuseDrafter.new(draft_model, model, capacity, sources: body.filter_map(&:tap), head: head.head_weight) if draft_model
      Build.new(capacity, share, body, head, drafter)
    end

    # Memory left free when the context size is chosen here: the driver's
    # and this process's allocations beside the arenas (about 32 MiB on an
    # RX 7900 XTX) and some room for other processes.
    MARGIN = 100 * 2**20
    # With less than this left, the image encoder closes once it has read a
    # request's images, which costs the next image about 0.7 s. On Windows: a
    # desktop's programs take what is left, and for them Windows would move
    # part of the model to system memory.
    ENCODER_SPARE = Gem.win_platform? ? 2 * 2**30 : 0
    # Chosen context sizes are multiples of this, and at least this.
    STEP = 4096

    # The graphs that fit, and how they were chosen: :resident (all of it fits),
    # :shared (the drafter shares memory with prefill) or :reduced
    # (sharing, at a smaller context than requested; only when not
    # explicit). An explicit size gets no margin and is never reduced.
    # Raises when nothing fits.
    def self.plan(model, draft_model, requested, explicit:, available:)
      limit = explicit ? available : available-MARGIN
      resident = build(model, draft_model, requested)
      return [resident, :resident] if resident.bytes <= limit
      top = draft_model ? build(model, draft_model, requested, share: true) : resident
      return [top, :shared] if draft_model && top.bytes <= limit
      largest = largest_fit(model, draft_model, requested, top, limit)
      mib = ->(bytes) { bytes / 2**20 }
      hint = draft_model ? ' (or pass --disable-draft)' : ''
      if explicit
        detail = largest ? "up to #{largest.capacity} tokens fit" : 'no context fits'
        raise "GPU memory is full: a context of #{requested} tokens needs #{mib.(top.bytes)} MiB and " \
              "#{mib.(available)} MiB are free; #{detail}#{hint}"
      end
      unless largest
        raise "GPU memory is full: #{mib.(available)} MiB are free, too little for a context of #{STEP} tokens#{hint}"
      end
      [largest, :reduced]
    end

    # The largest multiple of STEP below requested whose graphs fit in limit
    # bytes: first where the line through the sizes at STEP and at requested
    # (top) meets the limit, then down a step at a time.
    def self.largest_fit(model, draft_model, requested, top, limit)
      share = !!draft_model
      return if requested <= STEP
      low = build(model, draft_model, STEP, share: share)
      low_bytes, top_bytes = low.bytes, top.bytes
      return unless low_bytes <= limit
      per_token = (top_bytes-low_bytes).fdiv(requested-STEP)
      capacity = per_token.positive? ? STEP + ((limit-low_bytes)/per_token).floor : requested
      capacity = (capacity/STEP*STEP).clamp(STEP, requested-STEP)
      while capacity > STEP
        candidate = build(model, draft_model, capacity, share: share)
        return candidate if candidate.bytes <= limit
        capacity -= STEP
      end
      low
    end

    # share_drafter: the drafter's arena and the target's prefill workspaces
    # share device memory (SharedRegion); the drafter's features then wait
    # in a ring until decoding. build: graphs (from build) for the first
    # bind, if its capacity and sharing match.
    def initialize(model, vocab, capacity, draft: nil, gpu_index: nil, images: nil, image_token: nil, share_drafter: false,
                   build: nil, **options)
      super(capacity, **options)
      @model, @vocab, @gpu_index, @images, @image_token = model, vocab, gpu_index, images, image_token
      @draft_model = GGUF.new(draft) if draft
      @share_drafter = share_drafter && !!draft
      @build = build
    end

    # Without images (when the image encoder cannot fit).
    def disable_images
      @images = nil
      @target&.set_images(nil, nil)
    end

    # The VRAM that the image encoder could have, moving the drafter out.
    def room_for_images = Compute.vram_available(@gpu_index) + (@region && !@released ? @region.bytes : 0)

    # With fewer tokens than this in common beside the system message, a chat is
    # read again on another day.
    LONG = 16_384

    # ids, or what they would have been on the day when the conversation began
    # that they go on from, if it is a long one. A chat starts with the date: on
    # another day, nothing that was read of it could be used, and to read 300,000
    # tokens again takes five minutes. date: where the date's tokens are.
    # system_end, key: those that generate gets.
    def with_its_date(ids, date, system_end, key)
      from, to = date.begin, date.end+1
      known = [(@target&.tokens if key == @key), *@parked.filter_map { |entry| entry.tokens if entry.key == key }].compact
      known.select! { |tokens| tokens[0, from] == ids[0, from] }
      return ids if known.all? { |tokens| tokens[date] == ids[date] }
      shared, tokens = known.map { |tokens| [(to...tokens.size).find { |i| tokens[i] != ids[i] } || tokens.size, tokens] }
                            .max_by { |n, tokens| [n, tokens[date] == ids[date] ? 1 : 0] }
      shared-system_end < LONG ? ids : ids[0, from] + tokens[date] + ids[to..]
    end

    # What a saved session (Citri::PromptCache#save_session) depends on: the
    # model files, by name, size and a digest of their first 4 MiB (the
    # metadata and the tensor layout), the options and the layer groups, which
    # change the state's layout, and the state's size.
    def fingerprint
      @files ||= [@model.path, @draft_model&.path].compact.map do |path|
        "#{File.basename(path)} #{File.size(path)} #{Digest::SHA256.hexdigest(File.binread(path, 4 << 20))}"
      end
      (['MuseGlimmer15/RX7900XTX'] + @files + [('drafter shares memory' if @share_drafter)].compact + ["#{MuseGlimmer::LAYERS_PER_GROUP} layers per group", "state #{state_bytes}"]).join('; ')
    end

    # The bytes the shared region saves (nil without one).
    def shared_bytes = @region&.saved_bytes

    # Allocates the device state, so that a context the card cannot hold fails
    # before the first request.
    def allocate(sampling) = bind(prepare_sampling(sampling, []), 0)

    # The ways in which an answer's tokens are computed: how many at a time,
    # and in how many rows. Single steps, both sizes of the trees of drafts, in
    # which each token has a wrong one beside it here, and chains of each width.
    # Each at least three times, since it also reads what it left in the cache,
    # and for sixteen tokens or more, since the rounding of a few says little.
    CHECKED = [[1, 1], [8, 16], [4, 8], *[2, 3, 4, 5, 6, 7, 8, 16].map { |width| [width, width] }]
              .flat_map { |way| [way]*[(16.0/way.first).ceil, 3].max }.freeze

    # For SelfCheck, before any request (whose penalties would change the
    # scores): reads the first ids as a prompt and the rest in each of these
    # ways. Returns the target's rows after those (the likeliest tokens and
    # their scores), and leaves the context empty.
    def check_rows(ids, prompt_tokens)
      if @share_drafter
        @drafter.evict
        @target.restore_prefill_images
      end
      @target.rewind(0, nil)
      @target.prefill(ids.first(prompt_tokens))
      rest = ids.drop(prompt_tokens)
      CHECKED.flat_map { |count, rows| check_window(rest.shift(count), rows) }
    ensure
      @target.rewind(0, nil)
    end

    private

    def check_window(ids, rows)
      return [@target.step(ids.first)] if rows == 1
      if rows > ids.size
        parents = [nil] + (1...rows).map { |row| (row-1)/2*2 }
        path = (0...rows).step(2).to_a
        ids = ids.flat_map { |id| [id, 0] }
      end
      path ||= (0...rows).to_a
      @target.verify(ids, parents).values_at(*path).tap { @target.commit(path) }
    end

    def prepare_sampling(sampling, ids) = sampling.for_generation(@vocab, ids)
    def begin_prompt
      @target.sampling = @sampling
      @drafter&.flush_injection
      @encode_images = !!@images
    end

    def release_device
      @lifetime&.close
      @lifetime = nil
    end

    def bind(sampling, _prompt_tokens)
      @sampling = sampling
      open_graphs unless @target
    end

    def open_graphs
      # The new graphs allocate their memory anew, so the encoder gives it up.
      @images.close_gpu if @released
      @released = false
      release_graph
      @lifetime = Compute::Lifetime.new
      build, @build = @build, nil
      unless build && build.capacity == @capacity && build.share == @share_drafter
        build = self.class.build(@model, @draft_model, @capacity, share: @share_drafter)
      end
      graphs = build.body + [build.head]
      # With images encoded on the GPU, the drafter stays in a region of its
      # own when it does not share one, so that the encoder can take its
      # memory (make_room).
      @region = if @share_drafter
                  SharedRegion.new(graphs, build.drafter)
                elsif build.drafter && images_on_gpu?
                  SharedRegion.new([], build.drafter)
                end
      taps = @draft_model ? @draft_model.metadata.fetch('dflash.target_layers') : []
      MuseVerifier.open(@model, @capacity, taps: taps, batch: MuseGlimmer::RING_SLACK,
                        gpu_index: @gpu_index, lifetime: @lifetime, graphs: graphs, region: (@region if @share_drafter),
                        ring: (window if @share_drafter)) do |target|
        @target = target
        target.set_images(@images, @image_token) if @images
        if @draft_model
          MuseDraft.open(@draft_model, @model, @capacity, target, lifetime: @lifetime, graph: build.drafter, region: @region) do |d|
            @drafter = @region ? ResidentDrafter.new(d) : d
          end
        end
      end
      if images_on_gpu?
        @vram = VRAMCounter.new(Compute.pci_address(@target.context))
        @images.gpu = [@vram.address, Compute.device_name(@target.context)]
        @images.gate = method(:make_room)
        # With the drafter out, the encoder has its place.
        @images.memory_short = -> { @released || Compute.vram_available(@gpu_index) < ENCODER_SPARE }
      end
    end

    def images_on_gpu? = @images && @images.device != :cpu

    # Before the image encoder opens on the GPU (Images#gate): leaves bytes
    # of VRAM free, giving the encoder the region's memory (the drafter's,
    # and with sharing the prefill workspaces') when needed. Refuses the
    # image when it cannot.
    def make_room(bytes)
      available = Compute.vram_available(@gpu_index)
      return if available >= bytes
      unless @region && !@released && available + @region.bytes >= bytes
        message = "GPU memory is full: an image needs #{bytes / 2**20} MiB and #{available / 2**20} MiB are free"
        raise Images::NoRoom, message
      end
      warn 'moving the drafter out of GPU memory for the image encoder'
      @drafter.evict
      used = @vram.used
      Compute.check(Compute.release_region(@region.region))
      @released = true
      @vram.wait { |now| now <= used - @region.bytes + VRAMCounter::SLACK }
      @before_encoder = @vram.used
    end

    # Before the text model runs again: the encoder closes and the region
    # gets memory back; without sharing, the drafter comes back too (with
    # sharing, decode brings it back after prefill).
    def restore_text(timings)
      return unless @released
      excluded(timings) do
        @images.close_gpu
        @vram.wait { |now| now <= @before_encoder + VRAMCounter::SLACK }
        Compute.check(Compute.acquire_region(@region.region))
        @released = false
        unless @share_drafter
          warn 'reloading the drafter'
          @drafter.restore
        end
      end
    end

    def window = @draft_model&.metadata&.fetch('dflash.attention.sliding_window')

    # Moving the drafter is neither prefill nor decode.
    def excluded(timings, &work) = timings ? timings.excluded(&work) : yield

    # The drafter needs the features of the last positions of its window.
    def prefill_segment(ids, pos, stop, timings)
      # The images prefill will reach, encoded before it starts, since the
      # encoder may take the drafter's memory (make_room). Encoding is
      # neither prefill nor decode.
      begin
        if @encode_images
          @encode_images = false
          excluded(timings) { @images.encode(ids, pos) { timings&.advance_prompt(0) } }
        end
      ensure
        # Also when the client leaves meanwhile: another program could take
        # the memory before the next request.
        restore_text(timings)
      end
      return prefill_shared(ids, pos, stop, timings) if @share_drafter
      window = self.window
      # Everything before this suffix falls out of the drafter's sliding window.
      @drafter.rewind(nil) if @drafter && stop-pos > window
      # A checkpoint at the stop holds the drafter's window. Where the cache
      # will keep none (or has no room, --cache-size 0), only decode needs it.
      kept = state_bytes <= @budget && checkpoint_plan[stop]
      tail = (kept ? stop : ids.size-1)-(window || 0)
      @target.prefill(ids.slice(pos, stop-pos), tails: true) do |first, n|
        begin
          timings&.advance_prompt(n)
        rescue Cancelled
          back_to_checkpoint if @drafter
          raise
        end
        next unless @drafter
        from = [tail, first].max
        @drafter.inject(from, from-first, first+n-from) if first+n > from
      end
    end

    # Within a segment, the drafter may lack features of its prefix: a
    # cancelled prefill goes back to where both were last saved.
    def back_to_checkpoint
      join_pending_snapshot
      position = @checkpoints.keys.max || 0
      restore(position, @checkpoints[position])
    end

    # With a shared region the drafter is out: the segment's rows that its
    # window will need go to the feature ring, injected at the end of the
    # system message and of the prompt.
    def prefill_shared(ids, pos, stop, timings)
      window = self.window
      excluded(timings) do
        @drafter.evict
        @target.restore_prefill_images
      end
      unless @drafter.deferred&.last == pos
        @drafter.forget_rings if @drafter.deferred
        @drafter.deferred = [pos, pos]
      end
      tail = stop-window
      @target.prefill(ids.slice(pos, stop-pos), tails: true) do |first, n|
        begin
          timings&.advance_prompt(n)
        rescue Cancelled
          back_to_checkpoint
          raise
        end
        from = [tail, first].max
        @target.ring_store(from, from-first, first+n-from) if first+n > from
      end
      from = @drafter.deferred.first
      if stop-from > window
        @drafter.forget_rings
        from = stop-window
      end
      @drafter.deferred = [from, stop]
      # The checkpoints after the prompt's last segment and the system message
      # must hold a current drafter (see Citri::PromptCache), so the drafter
      # comes back now.
      restore_drafter(stop, timings) if stop == ids.size-1 || stop == @system_end
    end

    # The drafter back in the region, with the features the prompt left.
    def restore_drafter(boundary, timings)
      unless @drafter.resident?
        warn 'reloading the drafter'
        excluded(timings) { @drafter.restore }
      end
      from, to = @drafter.deferred
      @drafter.deferred = nil
      return unless from
      raise "deferred features end at #{to}, not #{boundary}" unless to == boundary
      (from...to).step(@target.batch) do |position|
        n = [to-position, @target.batch].min
        @target.ring_load(position, n)
        @drafter.inject(position, 0, n)
      end
    end

    def decode(ids, boundary, limit, sampling, seed, timings, &emit)
      restore_text(timings)
      restore_drafter(boundary, timings) if @share_drafter
      rng = Random.new(seed)
      token = sampling.sample(@target.step(ids.last), rng)
      @drafter&.inject(boundary, 0, 1, defer: true)
      timings&.finish_prompt
      if @drafter
        # It keeps the tokens of the conversation from request to request.
        (@copy ||= CopyDraft.new).follow(ids) if MuseDFlash.copies?
        _, _, drafted, accepted, = MuseDFlash.decode(@target, @drafter, @vocab, token, limit, @capacity, @target.widest, sampling, rng,
                                                     Random.new(seed ^ 0x85ebca6b), DFlash2::MIN_SURVIVAL, copy: @copy, &emit)
        timings&.record_drafts(drafted, accepted)
      else
        limit.times do |i|
          break if Vocab.eog?(@vocab, token)
          yield token
          sampling = sampling.after_token(token)
          token = sampling.sample(@target.step(token), rng) if i+1 < limit
        end
      end
    end
  end
end
