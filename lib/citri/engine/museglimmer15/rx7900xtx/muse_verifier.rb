require_relative 'base'
require_relative 'muse_glimmer'

class Citri::Engine::MuseGlimmer15::RX7900XTX
  # Muse Glimmer target groups for DFlash2. Besides prompt batches, each group
  # records verification widths 2 to 8 and 16 as extra modes, up to 8 numbered
  # as Qwen4's (and as CITRI_PROFILE_VERIFY_WIDTH selects them). The
  # residual stream entering each tapped layer is the drafter's feature.
  # Rows that fail verification leave K/V beyond the committed position,
  # which later rows overwrite: the sliding-window rings hold RING_SLACK
  # positions past the window for that.
  # Verified rows may form a tree. They take consecutive cache slots, but each
  # has the rotary position of its depth and sees only its ancestors. When
  # the committed path skips rows, COMMIT_MODE moves its K/V together.
  class MuseVerifierGraph < MuseGlimmer
    WIDTH_MODES = {2=>2, 3=>16, 4=>3, 5=>17, 6=>18, 7=>19, 8=>4, 16=>20}.freeze
    COMMIT_MODE = 12
    MAX_ROWS = WIDTH_MODES.keys.max
    # The input words of each row's rotary position and its ancestors, and of
    # the path COMMIT_MODE reads (nil in the head's graph).
    attr_reader :tap, :depth, :ancestors, :path

    def verification_times(ctx, width) = prompt_times(ctx, *@verify.fetch(width))

    # The head group's word offset of output.weight, which the drafter reads
    # too.
    def head_weight = @weights.fetch('output.weight').first

    # Whether sixteen rows read each weight once (muse_verify_int8, for Q4_K
    # with one scale per super-block); other formats take the generic tiles.
    def wide? = !@tiled

    def self.groups(model, capacity, taps:, batch:, candidates: Sampling::CANDIDATES, split_temporaries: false)
      body(model, capacity, taps: taps, batch: batch, split_temporaries: split_temporaries) +
        [head(model, capacity, candidates: candidates)]
    end

    # The layer groups.
    def self.body(model, capacity, taps:, batch:, split_temporaries: false)
      count = model.metadata.fetch('muse-glimmer.block_count')
      groups = []
      first = 0
      while first < count
        last = [first+LAYERS_PER_GROUP, count].min
        group = new(model, first...last, capacity, batch: batch, taps: taps, split_temporaries: split_temporaries)
        # Long contexts leave room for fewer layers in an arena.
        while group.arena_bytes > Compute::MAX_ARENA_BYTES && last-first > 1
          last -= 1
          group = new(model, first...last, capacity, batch: batch, taps: taps, split_temporaries: split_temporaries)
        end
        groups << group
        first = last
      end
      groups
    end

    # The output head, which serves every request: the likeliest candidates
    # after the penalties, of which a request takes its top-k.
    def self.head(model, capacity, candidates: Sampling::CANDIDATES)
      new(model, [], capacity, batch: 16, logits: true, greedy: false, candidates: candidates)
    end

    def initialize(model, layers, capacity, taps: [], **kwargs)
      @tap_layers = taps
      super(model, layers, capacity, **kwargs)
    end

    private

    def projection_route(...)
      super.tap { |route| @tiled = true if @batch == 16 && route == :tile }
    end

    # Up to eight token rows, the attention gate's projection runs beside
    # attention instead of with Q, K and V: only the merge after attention
    # reads the gate. (With muse_verify_int8's 16 rows this gains nothing.)
    # It precedes attention here, without a barrier, so that placement keeps
    # the operands of both apart; schedule_prompt_attention swaps the two.
    def prompt_operations
      return super unless @batch.between?(2, 8)
      ops = super.dup
      @gates_beside_attention = {}
      ops.select { |kernel, _, _| kernel == 1 }.each do |attention|
        at = ops.index { |op| op.equal?(attention) }
        gate = ops[at+1][2][2]
        from = ops[0...at].rindex { |kernel, _, args| kernel.is_a?(Integer) && kernel >= KERNELS.size && args[2] == gate }
        raise 'expected the attention gate projection' unless from
        kernel, groups, args = ops.delete_at(from)
        # The projection before it now ends the group.
        ops[from-1] = ops[from-1].first(3)
        ops.insert(at-1, [kernel, groups, args, true])
        @gates_beside_attention[attention[2].object_id] = true
      end
      ops
    end

    # Attention is recorded first: it starts at once, and the gate's
    # workgroups fill the GPU around it.
    def schedule_prompt_attention(groups, args, heads, merge)
      return super unless @batch.between?(2, 8) && @gates_beside_attention.key?(args.object_id)
      gate = @prompt_dispatches.pop
      at = @prompt_dispatches.size
      super
      @prompt_dispatches[at][4] = true
      @prompt_dispatches.insert(at+1, gate)
    end

    def layer_input(h, layer)
      return unless @tap_layers.include?(layer)
      raise 'multiple feature taps in one group' if @tap
      @tap = h
    end

    def pinned_temporaries = super + [@tap].compact

    def relocate_extra_inputs(resolve)
      super
      @tap = resolve.call(@tap) if @tap
      @depth, @ancestors = [@depth, @ancestors].map(&resolve) if @depth
    end

    def rope_position
      @ancestors ||= alloc(1)
      @depth ||= alloc(1)
    end

    def tree_inputs = @batch <= MAX_ROWS ? [@depth, @ancestors] : []
    def extra_inputs = super + [@depth, @ancestors].compact.map { |words| [words, 1] }

    # The path: the count of rows, the first one's position and their indices.
    PATH_WORDS = 2+MAX_ROWS
    def extra_transfer_ranges = super + (@path ? [[@path, PATH_WORDS]] : [])

    def attention_caches(k, v, ring, blocks)
      @path ||= reserve(64) # as the other buffers, a multiple of 64 words
      (@caches ||= []) << [k, v, @path, ring, blocks*(ring.zero? ? 5 : 32)]
    end

    # The prefill schedule's own workspace and parameters (words first...last),
    # which nothing else reads: the shared region's range in this arena.
    attr_reader :prefill_span

    def build_prompt_schedule
      widest = @batch
      super
      @prefill_span = @last_prompt_span
      main = [@prompt_base, @prompt_params, @prompt_dispatches]
      @verify = {}
      WIDTH_MODES.each_key do |width|
        @batch = width
        super
        @verify[width] = [@prompt_base, @prompt_params, @prompt_dispatches]
      end
      @batch = widest
      @prompt_base, @prompt_params, @prompt_dispatches = main
      @commit_kernel = prompt_kernel('muse_commit_path') if @caches
    end

    # What only the prefill schedule reads, as words first...last: its span
    # and, with split temporaries, the batch-wide temporaries.
    def prefill_ranges = [@prefill_span, prefill_temporaries].compact

    # Raises unless only the prefill schedule reads prefill_ranges: the
    # decode step's dispatches and the verification schedules must not.
    def check_prefill_ranges
      ranges = prefill_ranges
      words = @dispatches.flat_map { |_, _, args| args } +
              @verify.each_value.flat_map { |_, data, ops| data.unpack('L*') + ops.flat_map { |op| op[1].unpack('L*') } }
      word = words.find { |w| ranges.any? { |first, last| w >= first && w < last } }
      raise format('decoding reads the prefill workspace (word %d of %p)', word, ranges) if word
    end

    # The byte ranges of the span to restore before prefilling: the prefill
    # parameters and the buffers that start zeroed.
    def prefill_image_ranges
      first, last = @prefill_span
      zero = @zero.select { |offset, words| offset >= first && offset+words <= last }
      [[@prompt_base*4, @prompt_params.bytesize]] + zero.map { |offset, words| [offset*4, words*4] }
    end
    public :prefill_span, :prefill_ranges, :check_prefill_ranges, :prefill_image_ranges

    def relocate_extra_schedules(resolve)
      super
      check_activations(@prompt_dispatches)
      @verify.each_value do |schedule|
        schedule[1] = schedule[1].unpack('L*').map(&resolve).pack('L*')
        schedule.last.each { |op| op[1] = op[1].unpack('L*').map(&resolve).pack('L*') }
        check_activations(schedule.last)
      end
    end

    def upload_extra_parameters(arena)
      super
      @verify.each_value { |base, data, _| arena[base*4, data.bytesize] = data }
    end

    def record_extra_schedules(ctx, previous, readback)
      super
      @verify.each do |width, (_, _, dispatches)|
        Compute.check(Compute.begin_extra(ctx, WIDTH_MODES.fetch(width)-2))
        record_prompt_rows(ctx, previous, width, dispatches)
        Compute.output(ctx, @output*4, width*@output_size*4) if readback
        Compute.check(Compute.finish(ctx))
      end
      return unless @caches
      Compute.check(Compute.begin_extra(ctx, COMMIT_MODE-2))
      Compute.inputs(ctx, [[@path*4, PATH_WORDS*4]])
      # The layers' caches are disjoint: one barrier after the last covers all.
      @caches.each_with_index do |params, i|
        record_grid(ctx, @commit_kernel, params.pack('L*').ljust(64, "\0"), (2*params.last+63)/64, 1, i+1 < @caches.size)
      end
      Compute.check(Compute.finish(ctx))
    end
  end

  # The target side of DFlash2: prompt batches, scalar steps and verification,
  # and the feature rows of the last run. With a lifetime (the server's), the
  # contexts outlive the block, and the verifier tracks the tokens whose K/V
  # it holds so that the prompt cache can save, restore and rewind them:
  # full-attention K/V by absolute position, the sliding-window rings as
  # state snapshots.
  class MuseVerifier
    attr_reader :position, :device, :batch, :tokens

    # The encoder whose image tokens (negative IDs, see Images) prompts may
    # contain, and the token that stands for them in the penalty history.
    # Muse Glimmer gives image tokens consecutive positions, as text.
    def set_images(images, token)
      @images, @image_token = images, token
    end

    # graphs: MuseVerifierGraph.groups, when the caller built them (for a
    # SharedRegion, region:). ring: positions of the feature ring that keeps
    # the taps' rows for a later injection (see ring_store).
    def self.open(model, capacity, taps:, batch:, candidates: Sampling::CANDIDATES, gpu_index: nil, lifetime: nil, graphs: nil,
                  region: nil, ring: nil)
      graphs ||= MuseVerifierGraph.groups(model, capacity, taps: taps, batch: batch, candidates: candidates)
      rows = Weights::MappedRows.new(model.path, model.tensors.fetch('token_embd.weight'))
      lifetime&.defer { rows.close }
      bind = lambda do |active, device|
        if active.size == graphs.size
          yield new(active, rows, model, candidates, batch, device, capacity, track: !!lifetime, ring: ring)
        else
          graph = graphs.fetch(active.size)
          previous = [active.last[1], active.last[0].output] unless active.empty?
          graph.run(resident: true, previous: previous, gpu_index: gpu_index, readback: graph == graphs.last,
                    lifetime: lifetime, region: region) do |ctx, arena, name|
            bind.call(active + [[graph, ctx, arena]], name)
          end
        end
      end
      bind.call([], nil)
    ensure
      rows&.close unless lifetime
    end

    def initialize(active, rows, model, candidates, batch, device, capacity, track: false, ring: nil)
      @active, @rows, @candidates, @batch, @device = active, rows, candidates, batch, device
      @width = model.metadata.fetch('muse-glimmer.embedding_length')
      @capacity = capacity
      @chain = active.map { |_, ctx, _| ctx }
      @taps = active.filter_map { |g, ctx, _| [ctx, g.tap] if g.tap }
      raise 'expected five feature taps or none' unless @taps.empty? || @taps.size == 5
      @ring = ring
      @taps.each { |ctx, _| Compute.check(Compute.side_create(ctx, ring*@width*4)) } if ring
      @tokens = [] if track
      @position = 0
    end

    def state_bytes = @active[0...-1].sum { |g, _, _| g.state_ranges.sum { |_, words| words*4 } }
    def kv_bytes(tokens) = @active.sum { |g, _, _| g.kv_bytes(tokens) }

    def transfer_kv(tokens, kv, stored_tokens = nil)
      settle
      pos = 0
      @active.each { |g, ctx, _| pos = g.transfer_kv(ctx, tokens, kv, stored_tokens, pos) }
    end

    # The sliding-window rings (and the groups' other state) at the current
    # position, as [states, nil] for the prompt cache.
    def snapshot
      settle
      Compute.check(Compute.run_chain(@chain, @active.size-1, Compute::SAVE_STATE))
      [@active[0...-1].flat_map { |g, _, arena| Compute.read_state(arena, g.state_ranges) }, nil]
    end

    # Back to `position`, whose snapshot holds the rings there (nil resets
    # them at position 0). Full-attention K/V past the position stay hidden
    # by the causal bound until new tokens overwrite them.
    def rewind(position, snapshot)
      raise ArgumentError, "missing checkpoint at #{position}" if position.positive? && !snapshot
      settle
      states, = snapshot
      reader = states&.each
      @active[0...-1].each do |g, _, arena|
        ranges = g.state_ranges
        Compute.write_state(arena, ranges, reader && Array.new(ranges.size) { reader.next })
      end
      Compute.check(Compute.run_chain(@chain, @active.size-1, Compute::LOAD_STATE))
      @tokens.slice!(position..)
      @position = position
      @history = plain(@tokens.last(Sampling::HISTORY)) if @history
      @pending = nil
    end

    # The request's settings, whose penalties apply to the tokens so far and
    # to those that follow.
    def sampling=(sampling)
      @sampling = sampling
      @history = sampling.penalties? ? plain((@tokens || []).last(Sampling::HISTORY)) : nil
    end

    # Prompt batches of the full width, the last one padded by repeating
    # its last position, which writes no K/V. With tails: true, a remainder
    # of up to longest_tail tokens runs as verification-width rows (the widest
    # at a time, then the rest, nine to fifteen as sixteen) instead of a padded
    # batch. Yields each run's position and token count before the next run
    # replaces its features.
    def prefill(ids, tails: false)
      raise RangeError, 'prompt exceeds context' if @position+ids.size > @capacity
      offset = 0
      while offset < ids.size
        rest = ids.size-offset
        batched = !tails || rest > longest_tail
        n = [rest, batched ? @batch : widest].min
        slice = ids.slice(offset, n)
        if batched
          forward(slice, 1, false, pad: @batch)
        else
          width = n > 8 ? 16 : n
          forward(slice, width == 1 ? 0 : MuseVerifierGraph::WIDTH_MODES.fetch(width), false, pad: width)
        end
        @tokens&.concat(slice)
        @history = (@history + plain(slice)).last(Sampling::HISTORY) if @history
        yield @position-n, n if block_given?
        offset += n
      end
    end

    # The most tokens that rows read sooner than a batch, here on. On the RX
    # 7900 XTX a batch takes 292 ms and 1.24 more for each 1,000 tokens that
    # precede it, and sixteen rows 20.1 and 0.039.
    def longest_tail
      return 63 if widest < 16
      16 * ((292+1.24e-3*@position) / (20.1+3.86e-5*@position)).floor
    end

    # Before prefilling after the drafter used the shared region: the
    # groups' prefill parameters and zeroed buffers.
    def restore_prefill_images
      @active.each { |g, ctx, _| Compute.check(Compute.restore_image(ctx)) if g.shared_spans }
    end

    # Rows row...row+count of the last run (positions position...) into the
    # feature ring, at each position modulo its size.
    def ring_store(position, row, count) = ring_copy(position, count, true) { |i| row+i }

    # The ring's positions position...position+count into rows 0...count of
    # the taps, where the drafter gathers them (count at most the batch).
    def ring_load(position, count)
      raise RangeError, 'more rows than a run holds' if count > @batch
      ring_copy(position, count, false) { |i| i }
    end

    # The first group's context, on the device all the groups share.
    def context = @chain.first

    # The five tap groups' contexts and the word offsets of their feature
    # rows (row i of the last run at offset+i*width), in tap order.
    def tap_sources = @taps

    # The head group's context and the word offset of its output.weight.
    def head_source = [@chain.last, @active.last.first.head_weight]

    # The widest verification that costs about as much as one row.
    def widest = @active.all? { |g, _, _| g.wide? } ? 16 : 8

    def verification_times(width)
      sums = Hash.new(0.0)
      @active.each { |g, ctx, _| g.verification_times(ctx, width).each { |name, ms| sums[name] += ms } }
      sums
    end

    def step(id)
      row = forward([id], 0, true).first
      @tokens&.push(id)
      row
    end

    # Rows describe the distribution after each input (anchor first). Nine to
    # fifteen inputs run as sixteen rows, which repeat the last position. With
    # parents, the ids after the anchor form a tree: parents[i] is the earlier
    # row that row i continues.
    def verify(ids, parents = nil)
      raise ArgumentError, 'verification widths are 1 to 16' unless ids.size.between?(1, 16)
      @pending = [@position, ids.dup]
      width = ids.size > 8 ? 16 : ids.size
      rows = forward(ids, width == 1 ? 0 : MuseVerifierGraph::WIDTH_MODES.fetch(width), true, pad: width, parents: parents)
      @position = @pending.first
      rows
    end

    # path: the accepted rows, from the anchor (row 0) down. The K/V of a path
    # that skips rows move with the next run (or settle); the feature rows
    # stay where the run left them.
    def commit(path)
      position, ids = @pending
      raise RangeError, 'invalid accepted path' unless path.first.zero? && path.last < ids.size
      if path.last >= path.size
        words = [path.size, position, *path].pack('L<*')
        @active[0...-1].each { |g, _, arena| arena[g.path*4, words.bytesize] = words }
        @unsettled = true
      end
      committed = ids.values_at(*path)
      @position = position + path.size
      @history = (@history + committed).last(Sampling::HISTORY) if @history
      @tokens&.concat(committed)
      @pending = nil
    end

    private

    # Moves the K/V of the last committed path now, before anything but a run
    # of the target reads them.
    def settle
      Compute.check(Compute.run_chain(@chain, @active.size-1, MuseVerifierGraph::COMMIT_MODE)) if @unsettled
      @unsettled = false
    end

    # Each row's rotary position and the rows it sees, as bits: the rows form
    # a chain unless parents says otherwise. Padding repeats the last row.
    def lineage(count, pad, parents)
      depth, seen = [], []
      count.times do |i|
        parent = parents ? parents[i] : i-1
        depth << (i.zero? ? @position : depth[parent]+1)
        seen << ((i.zero? ? 0 : seen[parent]) | 1 << i)
      end
      [depth, seen].map { |rows| rows.fill(rows.last, count...pad).pack('L<*') }
    end

    def plain(ids) = ids.map { |id| id.negative? ? @image_token : id }

    def ring_copy(position, count, to_ring)
      raise RangeError, 'more positions than the ring holds' if count > @ring
      row_bytes = @width*4
      pieces = []
      i = 0
      while i < count
        slot = (position+i) % @ring
        n = [count-i, @ring-slot].min
        pieces << [yield(i), slot, n]
        i += n
      end
      @taps.each do |ctx, tap|
        triples = pieces.flat_map { |row, slot, n| [(tap*4)+row*row_bytes, slot*row_bytes, n*row_bytes] }
        Compute.check(Compute.side_copy(ctx, triples.pack('Q*'), to_ring))
      end
    end

    def forward(ids, mode, head, pad: ids.size, parents: nil)
      # Their K/V would go over whatever follows the cache in device memory.
      raise RangeError, 'rows past the context' if @position+ids.size > @capacity
      graph, _, arena = @active.first
      images = ids if ids.any?(&:negative?)
      ids = plain(ids) if images
      @rows.gather(ids) { |bytes| arena.pointer(graph.input*4, bytes) }
      images&.each_with_index do |id, i|
        next unless id.negative?
        raise ArgumentError, 'image tokens need an image encoder' unless @images
        image, = @images.fetch(id)
        raise 'Muse Glimmer images take one position per token' unless image.n_pos == image.count
        arena[(graph.input+i*@width)*4, @width*4] = @images.row(id)
      end
      positions = ((@position...@position+ids.size).to_a + [@position+ids.size-1]*(pad-ids.size)).pack('L<*')
      if pad > ids.size
        padding = (pad-ids.size)*@width*4
        arena[(graph.input+ids.size*@width)*4, padding] = "\0" * padding
      end
      depths, ancestors = pad <= MuseVerifierGraph::MAX_ROWS ? lineage(ids.size, pad, parents) : positions
      @active.each do |g, _, a|
        next if !head && g == @active.last.first
        a[g.position*4, positions.bytesize] = positions
        next unless g.depth
        a[g.depth*4, depths.bytesize] = depths
        a[g.ancestors*4, ancestors.bytesize] = ancestors if ancestors
      end
      if head && @candidates.positive?
        g, _, a = @active.last
        history = g.write_penalties(a, @sampling, @history, ids, parents, rows: pad)
        @history = history unless @pending
      end
      # Prompt batches (mode 1) take long enough to wait for asleep.
      Compute.check(if @unsettled
                      Compute.run_target(@chain, @active.size, head ? 1 : 0, mode, MuseVerifierGraph::COMMIT_MODE, 0)
                    else
                      Compute.run_chain(@chain, head ? @active.size : @active.size-1, mode, mode != 1)
                    end)
      @unsettled = false
      @position += ids.size
      return unless head
      g, _, a = @active.last
      bytes = @candidates*8
      ids.size.times.map { |i| a[g.output*4+i*bytes, bytes] }
    end
  end
end
