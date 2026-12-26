require 'minitest/autorun'
require 'minitest/mock'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# A card that cannot run the model is refused before 19 GB are downloaded.
class StartUpTest < Minitest::Test
  Muse = Citri::Engine::MuseGlimmer15::RX7900XTX
  GIB = 2**30
  Resolved = Class.new(StandardError)

  # Starts the engine up to where it would download or open the model.
  def start(driver: 'AMD Radeon RX 7900 XTX', free: 22 * GIB, missing: true, **options)
    answer = ->(*) { driver.is_a?(Exception) ? raise(driver) : {id: 1, version: 2, card: driver} }
    Muse::Compute.stub(:driver, answer) do
      Muse::Compute.stub(:vram_available, free) do
        Muse::Models.stub(:missing?, missing) do
          Muse::Models.stub(:resolve, ->(*) { raise Resolved }) { Muse.new(**options) }
        end
      end
    end
  end

  def test_another_card
    error = assert_raises(ArgumentError) { start(driver: ArgumentError.new('No RDNA3 Radeon is visible to Vulkan')) }
    assert_equal 'No RDNA3 Radeon is visible to Vulkan. This engine needs a Radeon RX 7900 XTX.', error.message
  end

  def test_a_card_that_was_named_and_is_another
    error = assert_raises(ArgumentError) { start(driver: ArgumentError.new('Vulkan GPU 1 is NVIDIA. Citri requires an RDNA3 Radeon.')) }
    assert_equal 'Vulkan GPU 1 is NVIDIA. Citri requires an RDNA3 Radeon. This engine needs a Radeon RX 7900 XTX.', error.message
  end

  def test_no_vulkan_driver
    error = assert_raises(ArgumentError) { start(driver: RuntimeError.new('Vulkan returned -9')) }
    assert_match(/\AVulkan returned -9: install the driver, AMD Software: Adrenalin Edition\. .*RX 7900 XTX/, error.message)
  end

  # A Radeon with 16 GB passes for RDNA3 but has no room.
  def test_too_little_memory_before_the_download
    error = assert_raises(ArgumentError) { start(free: 14.9 * GIB) }
    assert_match(/14\.9 GiB of GPU memory are free, and the model needs 16\.4/, error.message)
  end

  # With the model on disk, the engine finds the context that fits.
  def test_little_memory_with_the_model_on_disk
    assert_raises(Resolved) { start(free: 14.9 * GIB, missing: false) }
  end

  def test_enough_memory
    assert_silent { assert_raises(Resolved) { start } }
  end

  # The original runs on it, with a smaller context.
  def test_a_card_that_nobody_has_tried
    _, error = capture_io { assert_raises(Resolved) { start(driver: 'AMD Radeon RX 7900 XT') } }
    assert_match(/\Acitri: [^\n]*tried only on the Radeon RX 7900 XTX[^\n]*AMD Radeon RX 7900 XT\b[^\n]*\n\z/, error)
  end

  def test_the_card_that_was_asked_for
    asked = []
    Muse::Models.stub(:resolve, ->(*) { raise Resolved }) do
      Muse::Compute.stub(:driver, ->(index) { asked << index; raise ArgumentError, 'x' }) do
        assert_raises(ArgumentError) { Muse.new(gpu: '1') }
      end
    end
    assert_equal [1], asked
  end
end
