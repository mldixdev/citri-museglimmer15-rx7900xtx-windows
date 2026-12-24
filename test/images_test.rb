require 'minitest/autorun'
require 'tempfile'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# Where images are read. The projector itself is llama.cpp's (Vision, in C);
# here a recorder stands in for it, with the native methods' arguments and
# results.
class ImagesTest < Minitest::Test
  Images = Citri::Engine::MuseGlimmer15::RX7900XTX::Images
  WIDTH = 2
  TOKENS = 3

  module Recorder
    class << self
      attr_reader :encoded, :open
      attr_accessor :gpu_failure

      def reset
        @encoded, @open, @gpu_failure = [], [], nil
      end

      def native_open(_mmproj, _vocab, _width, _threads, gpu, name)
        raise gpu_failure if gpu && gpu_failure
        (gpu ? "gpu #{gpu} #{name}" : 'cpu').tap { |handle| @open << handle }
      end

      def close(handle) = @open.delete_at(@open.index(handle))
      def tokenize(_handle, _bytes) = [(0...TOKENS).flat_map { |i| [i, 0, 0] }.pack('L*'), TOKENS]

      def encode(handle, bytes)
        @encoded << [handle, bytes]
        [[bytes.ord].pack('e')*(TOKENS*WIDTH), *tokenize(handle, bytes)]
      end
    end
  end

  def setup
    Recorder.reset
    Images.const_set(:Vision, Recorder)
    @projector = Tempfile.create('mmproj', binmode: true)
    string = ->(s) { [s.bytesize].pack('Q<') + s }
    pairs = Images::SHAPE.map do |key, value|
      string.("clip.vision.#{key}") + (value.is_a?(String) ? [8].pack('L<') + string.(value) : [4, value].pack('L<2'))
    end
    pairs << string.('general.architecture') + [8].pack('L<') + string.('clip')
    @projector.write("GGUF#{[3, 0, pairs.size].pack('L<Q<2')}#{pairs.join}\0".b.ljust(4096, "\0"))
    @projector.close
  end

  def teardown
    Images.send(:remove_const, :Vision)
    File.unlink(@projector.path)
  end

  def images(**options) = Images.new(@projector.path, nil, WIDTH, threads: 1, **options)

  # Reads one image per letter in a request of its own.
  def read(images, letters, &between)
    pending, ids = {}, []
    letters.each_char do |bytes|
      index, tokens = images.ids(bytes)
      pending[index] = bytes
      ids.concat(tokens)
    end
    images.with(pending) do
      images.encode(ids, 0, &between)
      ids.map { |id| images.row(id).unpack('e*') }
    end
  end

  def test_an_image_the_gpu_has_no_room_for_is_read_on_the_cpu
    images = images()
    images.gpu = ['0000:03:00.0', 'RX 7900 XTX']
    room = false
    images.gate = ->(_bytes) { raise Images::NoRoom, 'GPU memory is full' unless room }
    rows = nil
    _, log = capture_io { rows = read(images, 'a') }
    assert_equal [['cpu', 'a']], Recorder.encoded
    assert_equal [[97.0, 97.0]]*TOKENS, rows
    assert_match(/CPU/, log)
    room = true
    read(images, 'b')
    assert_equal ['gpu 0000:03:00.0 RX 7900 XTX', 'b'], Recorder.encoded.last
  end

  # A build without ggml's Vulkan backend, or memory that another program took
  # after the gate looked.
  def test_an_encoder_that_does_not_open_on_the_gpu_leaves_the_image_to_the_cpu
    [ArgumentError.new('ggml has no GPU at 0000:03:00.0'), IOError.new('could not open the vision encoder')].each do |failure|
      Recorder.reset
      Recorder.gpu_failure = failure
      images = images()
      images.gpu = ['0000:03:00.0', 'RX 7900 XTX']
      capture_io { read(images, 'a') }
      assert_equal [['cpu', 'a']], Recorder.encoded
    end
  end

  def test_other_errors_while_making_room_are_not_hidden
    images = images()
    images.gpu = ['0000:03:00.0', 'RX 7900 XTX']
    images.gate = ->(_bytes) { raise 'Vulkan returned -4' }
    assert_raises(RuntimeError) { read(images, 'a') }
    assert_empty Recorder.encoded
  end

  def test_a_reader_kept_off_the_gpu_never_asks_it_for_room
    images = images(device: :cpu)
    images.gate = ->(_bytes) { flunk 'asked for GPU memory' }
    read(images, 'a')
    assert_equal [['cpu', 'a']], Recorder.encoded
    assert_equal ['cpu'], Recorder.open
  end

  def test_a_reader_kept_on_the_gpu_refuses_what_does_not_fit
    images = images(device: :gpu)
    images.gpu = ['0000:03:00.0', 'RX 7900 XTX']
    images.gate = ->(_bytes) { raise Images::NoRoom, 'GPU memory is full' }
    assert_raises(ArgumentError) { read(images, 'a') }
    assert_empty Recorder.encoded
  end

  # The first request reads two images with one opening; whether the encoder
  # is still there for the next request is up to memory_short.
  def test_the_encoder_leaves_the_gpu_between_requests_only_when_memory_is_short
    { true => %w[cpu], false => ['cpu', 'gpu 0000:03:00.0 RX 7900 XTX'] }.each do |short, left|
      Recorder.reset
      images = images()
      images.gpu = ['0000:03:00.0', 'RX 7900 XTX']
      openings = 0
      images.gate = ->(_bytes) { openings += 1 }
      images.memory_short = -> { short }
      read(images, 'ab')
      assert_equal 1, openings
      assert_equal left, Recorder.open
      read(images, 'c')
      assert_equal short ? 2 : 1, openings
      assert_equal %w[a b c], Recorder.encoded.map(&:last)
    end
  end

  def test_a_client_that_leaves_does_not_keep_the_encoders_memory
    images = images()
    images.gpu = ['0000:03:00.0', 'RX 7900 XTX']
    images.memory_short = -> { true }
    turns = 0
    assert_raises(Interrupt) { read(images, 'ab') { raise Interrupt if (turns += 1) == 2 } }
    assert_equal %w[cpu], Recorder.open
  end

  def test_a_client_that_leaves_stops_the_images_that_wait
    images = images(device: :cpu)
    turns = 0
    assert_raises(Interrupt) { read(images, 'abc') { raise Interrupt if (turns += 1) == 2 } }
    assert_equal [['cpu', 'a']], Recorder.encoded
  end
end
