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
      attr_accessor :gpu_failure, :encode_failure

      def reset
        @encoded, @open, @gpu_failure, @encode_failure = [], [], nil, nil
      end

      def native_open(_mmproj, _vocab, _width, _threads, gpu, name)
        on_gpu = gpu || name
        raise gpu_failure if on_gpu && gpu_failure
        (on_gpu ? "gpu #{gpu} #{name}" : 'cpu').tap { |handle| @open << handle }
      end

      def close(handle) = @open.delete_at(@open.index(handle))
      def tokenize(_handle, _bytes) = [(0...TOKENS).flat_map { |i| [i, 0, 0] }.pack('L*'), TOKENS]

      def encode(handle, bytes)
        raise encode_failure if encode_failure && handle != 'cpu'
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

  # The encoder allocates its buffers with the first image, after the gate
  # looked.
  def test_an_image_the_gpu_fails_to_read_is_read_on_the_cpu
    images = images()
    images.gpu = ['0000:03:00.0', 'RX 7900 XTX']
    Recorder.encode_failure = RuntimeError.new('could not encode the image')
    rows = nil
    _, log = capture_io { rows = read(images, 'ab') }
    assert_equal [97.0, 98.0].flat_map { |value| [[value]*WIDTH]*TOKENS }, rows
    assert_match(/CPU/, log)
    assert_equal %w[cpu], Recorder.open
  end

  def test_a_reader_kept_on_the_gpu_says_that_it_failed
    images = images(device: :gpu)
    images.gpu = ['0000:03:00.0', 'RX 7900 XTX']
    Recorder.encode_failure = RuntimeError.new('could not encode the image')
    assert_raises(RuntimeError) { read(images, 'a') }
    assert_empty Recorder.encoded
  end

  # Without an address (Compute.pci_address is nil), the name is what tells
  # the GPU from the CPU.
  def test_a_gpu_without_an_address_is_found_by_its_name
    images = images()
    images.gpu = [nil, 'RX 7900 XTX']
    read(images, 'a')
    assert_equal [['gpu  RX 7900 XTX', 'a']], Recorder.encoded
  end

  # Memory that cannot be measured counts as short, and takes neither the
  # image that was read nor the reason why a request ended.
  def test_a_failure_to_measure_the_memory_only_closes_the_encoder
    images = images()
    images.gpu = ['0000:03:00.0', 'RX 7900 XTX']
    images.memory_short = -> { raise 'Vulkan returned -1' }
    rows = nil
    _, log = capture_io { rows = read(images, 'a') }
    assert_equal [[97.0, 97.0]]*TOKENS, rows
    assert_match(/Vulkan returned -1/, log)
    assert_equal %w[cpu], Recorder.open
    turns = 0
    assert_raises(Interrupt) { capture_io { read(images, 'ab') { raise Interrupt if (turns += 1) == 2 } } }
    assert_equal %w[cpu], Recorder.open
  end

  # Another request that sends an image again moves it to the end of the
  # table: a request that is using the image waits for that.
  def test_an_image_stays_known_while_another_request_sends_it_again
    images = images(device: :cpu)
    index, tokens = images.ids('a')
    images.instance_variable_get(:@by_index).define_singleton_method(:delete) { |key| super(key).tap { sleep 0.2 } }
    again = Thread.new { images.ids('a') }
    Thread.pass until again.status == 'sleep'
    images.with({index => 'a'}) do
      assert_equal 1, images.encode(tokens)
      again.join
      again = Thread.new { images.ids('a') }
      Thread.pass until again.status == 'sleep'
      assert_equal 0, images.fetch(tokens.first).last
    end
  ensure
    again&.join
  end
end

# A client that leaves while the images are read, with the drafter out of the
# GPU for the encoder (make_room): another program could take the drafter's
# memory before the next request.
class DrafterReturnTest < Minitest::Test
  def test_a_client_that_leaves_does_not_keep_the_drafter_out
    [Citri::Cancelled, ArgumentError].each do |reason|
      images = Object.new
      images.define_singleton_method(:encode) { |*| raise reason }
      cache = Citri::Engine::MuseGlimmer15::RX7900XTX::MusePromptCache.allocate
      cache.instance_variable_set(:@images, images)
      cache.instance_variable_set(:@encode_images, true)
      back = 0
      cache.define_singleton_method(:restore_text) { |_timings| back += 1 }
      assert_raises(reason) { cache.send(:prefill_segment, [1], 0, 1, nil) }
      assert_equal 1, back
    end
  end
end

# How an image file becomes the RGB pixels that the encoder sees (Vision.decode).
class ImageDecodingTest < Minitest::Test
  Vision = Citri::Engine::MuseGlimmer15::RX7900XTX::Vision

  def pixels(base64)
    width, height, rgb = Vision.decode(base64.unpack1('m'))
    assert_equal width*height*3, rgb.bytesize
    rgb.unpack('C*').each_slice(3).to_a
  end

  # The same two pixels in PNG and in lossless WebP, which DeepSeek Harness
  # sends for large screenshots with an alpha channel.
  def test_png_and_webp_give_the_files_pixels
    ['iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAAD0lEQVR4nGPkEpHbFyACAAQUAWC668JZAAAAAElFTkSuQmCC',
     'UklGRiIAAABXRUJQVlA4TBYAAAAvAQAAAA9wCqgr+J7CY/6DBxWI6H8A'].each do |file|
      assert_equal [[10, 20, 30], [200, 100, 50]], pixels(file)
    end
  end

  # Clear, black, half black and nearly white: a diagram exported without a
  # background, whose clear pixels are black, must not turn all black.
  def test_what_is_transparent_shows_a_white_page
    ['iVBORw0KGgoAAAANSUhEUgAAAAQAAAABCAYAAAD5PA/NAAAAFUlEQVR4nGNggID/DAwMDb9+/foPABVRBW2donm1AAAAAElFTkSuQmCC',
     'UklGRiQAAABXRUJQVlA4TBgAAAAvAwAAEB8w+qM/+gKCoudMD8DoUOyI/gc='].each do |file|
      assert_equal [255, 0, 127, 250], pixels(file).map(&:first)
    end
  end

  # Clear, white and nearly white.
  def test_a_drawing_that_is_all_light_gets_a_black_page
    file = 'iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAYAAAAb4BS0AAAAFklEQVR4nGNkYGBg+P/////nH38zAAAiZQbRiZOpGwAAAABJRU5ErkJggg=='
    assert_equal [[0, 0, 0], [255, 255, 255], [230, 240, 250]], pixels(file)
  end

  # Lossy, with the alpha channel apart: a dark square on nothing, 32 by 32.
  def test_lossy_webp_with_an_alpha_channel
    file = 'UklGRnQAAABXRUJQVlA4WAoAAAAQAAAAHwAAHwAAQUxQSBsAAAABDzD/ERFCIJDkLz3AAhH9DwAAAAB1AwAAAAAAVlA4IDIAAADwAwCd' \
           'ASogACAALjkolEohI6Ojg4A4S0gADxWrigtf4C3eKTs0hZogAP7/kpmswAAAAA=='
    rows = pixels(file).each_slice(32).to_a
    assert_equal [255, 255, 255], rows[2][2]
    rows[16][16].each { |value| assert_in_delta 20, value, 6 }
  end

  def test_files_that_are_no_image_are_refused
    webp = 'UklGRiIAAABXRUJQVlA4TBYAAAAvAQAAAA9wCqgr+J7CY/6DBxWI6H8A'.unpack1('m')
    ['', 'no image', webp.byteslice(0, 30), "\x89PNG\r\n\x1a\n".b].each do |file|
      error = assert_raises(ArgumentError) { Vision.decode(file) }
      assert_match(/could not decode/, error.message)
    end
  end

  # Two colours that are half and mostly clear, over the white page.
  def test_what_is_half_clear_mixes_with_the_page
    ['iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR42mM4kWLUwCVy4gQAD20DjRuVyI8AAAAASUVORK5CYII=',
     'UklGRiIAAABXRUJQVlA4TBYAAAAvAQAAEA9wCqgr+F4N+bjIwYOM6H8A'].each do |file|
      assert_equal [[227, 177, 152], [63, 71, 212]], pixels(file)
    end
  end

  # A light card, 60 by 60, and below it a dark line of 30 pixels: under 1 % of
  # what the image shows, but all of it next to what is clear.
  def test_a_dark_line_beside_a_light_shape_stays_visible
    rows = pixels('iVBORw0KGgoAAAANSUhEUgAAADwAAABACAYAAABGHBTIAAAAcUlEQVR42u3boREAIQxFQUIh6b+uVHAGc+awSGYQJ9inY3a+Tjzj/dpF9XZZwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDA0lrsHmbmL1+oVRVmOmgC35UIV5bLIqAAAAAASUVORK5CYII=').each_slice(60).to_a
    assert_equal [30, 30, 30], rows[62][20]
    assert_equal [255, 255, 255], rows[62][50]
  end

  # As some programs save a capture: the alpha channel is there, and all 0.
  def test_an_image_that_is_clear_everywhere_keeps_its_colours
    assert_equal [[10, 200, 30], [20, 40, 60], [250, 250, 250]], pixels('iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAYAAAAb4BS0AAAAFUlEQVR42mPgOiHHIKJhw/Dr1y8GABYzBFdBhZYDAAAAAElFTkSuQmCC')
  end

  # Without a PCI address, nil must not stand for "the CPU".
  def test_a_gpu_known_only_by_its_name_is_looked_for
    error = assert_raises(ArgumentError) { Vision.native_open('none.gguf', nil, 1, 1, nil, 'no such GPU') }
    assert_match(/ggml has no GPU/, error.message)
  end

  # The first picture of an animation: 4 by 3, with one clear pixel.
  def test_an_animated_webp_shows_its_first_picture
    file = 'UklGRqIAAABXRUJQVlA4WAoAAAASAAAAAwAAAgAAQU5JTQYAAAAAAAAAAABBTk1GRAAAAAAAAAAAAAMAAAIAAGQAAAJWUDhMKwAAAC8DgAAQFyAQSHEQgy0WTHbnzxObWDDFg+hu/gPqHyhkGwEOUQxt90T0Pzw' \
           'AQU5NRioAAAAAAAAAAAADAAACAABkAAAAVlA4TBEAAAAvA4AAAAdQrWpVq/+BiOh/AAA='
    rows = pixels(file)
    assert_equal [12, [10, 20, 30], [200, 100, 50], [255, 255, 255]], [rows.size, rows[0], rows[5], rows[11]]
  end
end
