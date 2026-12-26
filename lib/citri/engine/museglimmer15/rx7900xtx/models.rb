require_relative 'base'
require_relative 'core'

class Citri::Engine::MuseGlimmer15::RX7900XTX
  # Models named by -m, fetched from the Hugging Face Hub into its cache,
  # with the drafter and the vision projector their repository ships.
  module Models
    META = 'meta-models/Muse-Glimmer-1.5-30B-GGUF'
    UNSLOTH = 'unsloth/Muse-Glimmer-1.5-30B-GGUF'
    # unsloth ships one drafter and projector for all its quantizations. Its
    # Q5 files leave no room for the drafter at a 64K context, larger ones
    # exceed the card's memory, and NVFP4 is not read.
    UNSLOTH_QUANTS = %w[IQ2_XXS IQ2_XS IQ2_M IQ3_XXS IQ3_M IQ4_XS Q2_K_XL Q3_K_XL Q4_K_XL]
    # Those whose Q4_K matrices can be recoded for the faster kernels.
    RECODABLE_QUANTS = %w[Q4_K_XL]
    # Meta's files, as this port was tested: the commit, and each one's size
    # and SHA-256.
    META_COMMIT = '916bf4e6737f6e99751310a7d4c569f21da516aa'
    META_FILES = {
      'Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf' => {size: 15_686_273_440, sha256: 'ded20b3bb3e98b9872a53e6e4c59b4b2e4c77d793c9559ac5c534d415addeb91'},
      'dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf' => {size: 1_883_980_192, sha256: 'f60ab6dee1087d830cea161e8b9aa0190fe4e1dd857a78caa892aa2664f461d2'},
      'mmproj-Muse-Glimmer-1.5-30B-INT4.gguf' => {size: 1_664_293_760, sha256: '7b7ccaf0d05732d42c6c41add16616086cffdf426c7c55b9460db82429da2827'}
    }.freeze
    PRESETS = {
      'meta:int4' => {repo: META, model: 'Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf',
                      draft: 'dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf', mmproj: 'mmproj-Muse-Glimmer-1.5-30B-INT4.gguf', recode: true}
    }.merge(UNSLOTH_QUANTS.to_h do |quant|
      ["unsloth:UD-#{quant}", {repo: UNSLOTH, model: "Muse-Glimmer-1.5-30B-UD-#{quant}.gguf",
                               draft: 'dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf', mmproj: 'mmproj-Muse-Glimmer-1.5-30B-Q4_K_M.gguf',
                               recode: RECODABLE_QUANTS.include?(quant)}]
    end).freeze
    DEFAULT = 'meta:int4'

    module_function

    # Returns local paths for the target, the drafter and the projector, and
    # whether to recode the target (recode: nil takes the preset's, or true).
    # draft and vision: nil takes the preset's, true requires it, false
    # turns it off; a draft or mmproj path is used as given.
    def resolve(model, draft, vision, mmproj, recode = nil)
      preset = PRESETS[model]
      unless preset
        raise ArgumentError, "model not found: #{model} (presets: #{PRESETS.keys.join(', ')})" unless File.file?(model)
        raise ArgumentError, '--enable-draft needs a preset model; give --draft FILE' if draft == true
        raise ArgumentError, '--enable-vision needs a preset model; give --mmproj FILE' if vision == true && !mmproj
        return [model, draft.is_a?(String) ? draft : nil, vision == false ? nil : mmproj, recode != false]
      end
      parts = [:model]
      parts << :draft unless draft == false || draft.is_a?(String)
      parts << :mmproj unless mmproj || vision == false
      Citri::HFCache.check_room(META, META_FILES.slice(*preset.values_at(*parts))) if preset[:repo] == META
      target, *others = parts.map { |part| fetch(preset, part) }
      draft = others.shift if parts.include?(:draft)
      mmproj = others.shift if parts.include?(:mmproj)
      [target, draft || nil, vision == false ? nil : mmproj, recode.nil? ? preset[:recode] : recode]
    end

    # Whether the default model is still to be downloaded.
    def missing?(model)
      preset = PRESETS[model]
      return false unless preset && preset[:repo] == META
      file = preset[:model]
      !Citri::HFCache.cached(META, file, commit: META_COMMIT, size: META_FILES.fetch(file)[:size])
    end

    def fetch(preset, part)
      pin = preset[:repo] == META ? {commit: META_COMMIT, **META_FILES.fetch(preset[part])} : {}
      Citri::HFCache.fetch(preset[:repo], preset[part], **pin)
    end
  end
end
