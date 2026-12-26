require 'minitest/autorun'
require 'minitest/mock'
require_relative '../lib/citri/engine/museglimmer15/rx7900xtx'

# Which files the named models ask the Hugging Face cache for.
class ModelsTest < Minitest::Test
  Models = Citri::Engine::MuseGlimmer15::RX7900XTX::Models

  def fetched(model)
    asked = []
    Citri::HFCache.stub(:check_room, nil) do
      Citri::HFCache.stub(:fetch, ->(repo, file, **pin) { asked << [repo, file, pin]; "/cache/#{file}" }) { Models.resolve(model, nil, nil, nil) }
    end
    asked
  end

  # 20 GB free are enough for the model and not for what comes with it.
  def test_the_disk_must_have_room_for_every_file_before_the_first_one
    asked = []
    full = ->(repo, files) { asked << [repo, files.keys]; raise IOError, 'full' }
    Citri::HFCache.stub(:check_room, full) do
      Citri::HFCache.stub(:fetch, ->(*) { flunk 'it downloads' }) do
        [[nil, nil, nil], [false, false, nil], ['mine.gguf', nil, 'mine.mmproj']].each do |draft, vision, mmproj|
          assert_raises(IOError) { Models.resolve('meta:int4', draft, vision, mmproj) }
        end
      end
    end
    files = Models::META_FILES.keys
    assert_equal [files, files.first(1), files.first(1)].map { |names| [Models::META, names] }, asked
  end

  # The port was tested with these bytes; what Meta may publish later is not.
  def test_the_default_model_is_pinned_to_the_tested_files
    commit = '916bf4e6737f6e99751310a7d4c569f21da516aa'
    assert_equal [
      ['meta-models/Muse-Glimmer-1.5-30B-GGUF', 'Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf',
       {commit: commit, size: 15_686_273_440, sha256: 'ded20b3bb3e98b9872a53e6e4c59b4b2e4c77d793c9559ac5c534d415addeb91'}],
      ['meta-models/Muse-Glimmer-1.5-30B-GGUF', 'dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf',
       {commit: commit, size: 1_883_980_192, sha256: 'f60ab6dee1087d830cea161e8b9aa0190fe4e1dd857a78caa892aa2664f461d2'}],
      ['meta-models/Muse-Glimmer-1.5-30B-GGUF', 'mmproj-Muse-Glimmer-1.5-30B-INT4.gguf',
       {commit: commit, size: 1_664_293_760, sha256: '7b7ccaf0d05732d42c6c41add16616086cffdf426c7c55b9460db82429da2827'}]
    ], fetched('meta:int4')
  end

  def test_only_the_pinned_model_can_be_missing
    Citri::HFCache.stub(:cached, nil) do
      assert Models.missing?('meta:int4')
      refute Models.missing?('unsloth:UD-Q3_K_XL')
      refute Models.missing?('D:/models/mine.gguf')
    end
    Citri::HFCache.stub(:cached, '/cache/model.gguf') { refute Models.missing?('meta:int4') }
  end

  def test_the_other_models_follow_their_repository
    assert_equal [{}, {}, {}], fetched('unsloth:UD-Q3_K_XL').map { |_, _, pin| pin.compact }
  end
end
