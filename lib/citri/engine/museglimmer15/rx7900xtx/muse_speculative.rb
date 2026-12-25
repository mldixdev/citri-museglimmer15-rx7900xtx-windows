require_relative 'base'
require_relative 'muse_verifier'
require_relative 'muse_drafter'
require_relative 'muse_sampling'
require_relative 'dflash2'
require_relative 'copy_draft'

class Citri::Engine::MuseGlimmer15::RX7900XTX
  # Runs the Muse Glimmer drafter on the target's device. Committed rows
  # stay in the target's tap groups: the drafter gathers them on the GPU, so
  # they must be injected before the target's next run replaces them.
  # Deferred rows (at most sixteen) run with the next forecast; others run
  # at once, sixteen at a time, without a forecast.
  class MuseDraft
    # With a lifetime (the server's), the drafter outlives the block and can
    # save and restore its K/V rings.
    # graph: the MuseDrafter, when the caller built it (for a SharedRegion,
    # region:).
    def self.open(draft, target, capacity, verifier, lifetime: nil, graph: nil, region: nil)
      contexts, offsets = verifier.tap_sources.transpose
      head_context, head = verifier.head_source
      graph ||= MuseDrafter.new(draft, target, capacity, sources: offsets, head: head)
      raise ArgumentError, "the drafter's sources are not the verifier's taps" unless graph.sources == offsets
      raise ArgumentError, "the drafter's head is not the verifier's" unless graph.head == head
      embedding = Weights::MappedRows.new(target.path, target.tensors.fetch('token_embd.weight'))
      lifetime&.defer { embedding.close }
      graph.run(resident: true, shared: contexts+[head_context], lifetime: lifetime, region: region) do |ctx, arena, _|
        yield new(graph, ctx, arena, embedding)
      end
    ensure
      embedding&.close unless lifetime
    end

    def state_bytes = @graph.state_ranges.sum { |_, words| words*4 }

    # The arena as uploaded, after another user of the shared region.
    def restore_image = Compute.check(Compute.restore_image(@ctx))

    # The K/V rings after the committed rows, including a deferred set, as
    # [ranges, nil] for the prompt cache.
    def snapshot
      flush_injection
      Compute.check(Compute.run_chain([@ctx], 1, Compute::SAVE_STATE))
      [Compute.read_state(@arena, @graph.state_ranges), nil]
    end

    # Rings from a snapshot, or cleared (nil): a cleared drafter sees no
    # context until rows are injected again.
    def rewind(snapshot)
      @pending = nil
      Compute.write_state(@arena, @graph.state_ranges, snapshot&.first)
      Compute.check(Compute.run_chain([@ctx], 1, Compute::LOAD_STATE))
    end

    # Injects a deferred set now, while the target's last run still holds
    # its rows.
    def flush_injection
      pending, @pending = @pending, nil
      forecast(pending, pending[0], 0, MuseDrafter::INJECT_MODE) if pending
    end

    def initialize(graph, ctx, arena, embedding)
      @graph, @ctx, @arena, @embedding = graph, ctx, arena, embedding
      @seconds = Hash.new(0.0)
      @pending = nil
    end

    # Rows first...first+count of the target's last run hold the features of
    # positions position... .
    def inject(position, first, count, defer: false)
      @seconds ||= Hash.new(0.0)
      # A deferred set that no forecast took (past the context's end) is
      # stale once the target has run again.
      @pending = nil
      (0...count).step(MuseDrafter::BLOCK) do |i|
        n = [count-i, MuseDrafter::BLOCK].min
        rows = (first+i...first+i+n).to_a
        if defer && n == count
          @pending = [position, rows]
        else
          forecast([position+i, rows], position+i, 0, MuseDrafter::INJECT_MODE)
        end
      end
    end

    # The rows of the target's last run that verification accepted hold the
    # features of positions position... ; they run with the next forecast.
    def inject_path(position, path)
      @pending = [position, path]
    end

    # The forecast for the block at pos..pos+15 that starts with the anchor,
    # as dflash2.comp's lattice rows: sixteen candidates and 256 scores per
    # proposal row.
    attr_reader :seconds

    def lattice(pos, anchor)
      @seconds ||= Hash.new(0.0)
      forecast(@pending, pos, anchor)
      @pending = nil
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = @arena[@graph.output*4, @graph.lattice_bytes]
      @seconds[:read] += Process.clock_gettime(Process::CLOCK_MONOTONIC)-t
      result
    end

    # The lattice rows of the block's other proposals, after lattice.
    def rest_lattice
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Compute.check(Compute.run_chain([@ctx], 1, MuseDrafter::REST_MODE, true))
      @seconds[:rest] += Process.clock_gettime(Process::CLOCK_MONOTONIC)-t
      @seconds[:rests] += 1
      @arena[@graph.output*4+@graph.lattice_bytes, @graph.rest_bytes]
    end

    # GPU times of the last run, by kernel.
    def times = @graph.prompt_times(@ctx)

    private

    def forecast(rows, pos, anchor, mode = 1)
      position, sources = rows || [pos+MuseDrafter::BLOCK-1, []]
      # Without rows, row 0 writes into a block slot the forecast overwrites.
      # Rows past the count repeat the last position, which writes no K/V.
      injected = (position...position+[sources.size, 1].max).to_a
      injected += [injected.last]*(MuseDrafter::BLOCK-injected.size)
      @arena[@graph.gather*4, 4*(1+sources.size)] = [sources.size, *sources].pack('L<*')
      @arena[@graph.inject_position*4, 4*MuseDrafter::BLOCK] = injected.pack('L<*')
      @arena[@graph.position*4, 4*MuseDrafter::BLOCK] = (pos...pos+MuseDrafter::BLOCK).to_a.pack('L<*')
      if mode == 1
        @embedding.gather([anchor]) { |bytes| @arena.pointer(@graph.input*4, bytes) }
        @arena[@graph.anchor*4, 4] = [anchor].pack('L<')
      end
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Compute.check(Compute.run_chain([@ctx], 1, mode, true))
      key = mode == 1 ? :run : :inject
      @seconds[key] += Process.clock_gettime(Process::CLOCK_MONOTONIC)-t
      @seconds[mode == 1 ? :runs : :injections] += 1
    end
  end

  # The DFlash2 rounds after the first sampled token (the anchor): the
  # drafter forecasts a block after each anchor, and the target verifies
  # the anchor and up to width-1 proposals, a DFlash2::Tree, in one pass.
  # Yields each emitted token, at most limit, and stops at an
  # end-of-generation token. The anchor's deferred injection must be pending
  # in the drafter. copy: a CopyDraft that holds the tokens before the
  # anchor; a round that can copy its draft from them skips the drafter.
  module MuseDFlash
    # Whether rounds copy drafts (CITRI_COPY=0 leaves all to the drafter).
    def self.copies? = DFlash2.trees? && ENV['CITRI_COPY'] != '0'

    def self.decode(v, d, vocab, anchor, limit, capacity, width, sampling, rng, draft_rng, min_survival, copy: nil)
      clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      rounds = emitted = proposed = accepted = 0
      elapsed = Hash.new(0.0)
      emit = lambda do |id|
        break false if Vocab.eog?(vocab, id)
        yield id
        emitted += 1
        emitted < limit
      end
      live = emit.call(anchor)
      while live
        sampling = sampling.after_token(anchor)
        pos = v.position
        t = clock.call
        fits = [width, 8].find { |w| w <= width && pos+w <= capacity }
        tree = nil
        copy&.push(anchor)
        copied = copy && fits ? copy.propose(fits-1) : nil
        if copied
          # The drafter still needs the last round's features.
          d.flush_injection
          tree = DFlash2::Chain.new([anchor, *copied])
          ids = tree.ids
        elsif fits && DFlash2.trees?
          tree = DFlash2::Tree.new(d, pos, anchor, fits)
          ids = tree.ids
        else
          proposals = fits ? DFlash2.propose(d, pos, anchor, fits, sampling, draft_rng, min_survival) : []
          ids = [anchor, *proposals.map(&:first)]
        end
        elapsed[:draft] += clock.call-t
        t = clock.call
        rows = v.verify(ids, tree&.parents)
        elapsed[:verify_run] += clock.call-t
        if tree
          path, next_id, sampling = tree.follow(rows, sampling, rng)
        else
          good, next_id, sampling = DFlash2.accept(proposals, rows, sampling, rng)
          path = (0..good).to_a
        end
        # The answer ends at an end token or at the limit. Rows accepted from
        # there on would stay in the cache, and the next turn's prompt could
        # not extend it.
        last = (1...path.size).find { |i| i == limit-emitted || Vocab.eog?(vocab, ids[path[i]]) }
        path, next_id = path.first(last), ids[path[last]] if last
        v.commit(path)
        t = clock.call
        d.inject_path(pos, path)
        elapsed[:features] += clock.call-t
        rounds += 1
        if rounds == 20 && ENV['CITRI_PROFILE_DRAFT']
          d.times.sort_by { |_, ms| -ms }.each { |name, ms| warn 'draft GPU %-50s %8.3f ms' % [name, ms] }
          if ids.size == width
            v.verification_times(width).sort_by { |_, ms| -ms }.each { |name, ms| warn "verify #{width} GPU %-50s %8.3f ms" % [name, ms] }
          end
        end
        accepted += path.size-1
        proposed += ids.size-1
        path.drop(1).each { |row| copy&.push(ids[row]); live = emit.call(ids[row]); break unless live }
        anchor = next_id
        live = emit.call(anchor) if live
      end
      [rounds, emitted, proposed, accepted, elapsed]
    end
  end
end
