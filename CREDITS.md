# Credits

Who made what is in this repository and in the package, code and ideas alike. If something of yours is here without your name, please [open an issue](https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows/issues): it is a mistake, and it will be corrected.

## Citri

**[Kazuho Oku](https://github.com/kazuho)** wrote [Citri](https://github.com/kazuho/citri) and its [engine for Muse Glimmer 1.5 on the RX 7900 XTX](https://github.com/kazuho/citri-museglimmer15-rx7900xtx): the server, the prompt cache, the graphs, the shaders and the DFlash2 decoding for Linux (MIT). This port starts from version 0.3.6 of the engine and 0.1.5 of the core, and keeps their history.

These people have code in that history:

- **[unimo-chan](https://github.com/unimo-chan)**: faster prompts, planned checkpoints, and the RX 7900 XT, with the image encoder and the drafter leaving the card's memory when it is needed.
- **[lhl](https://github.com/lhl)**: faster prompts in the Qwen4 engine, from which this one came.
- **[tamayanaohito](https://github.com/tamayanaohito)**: a checkpoint near the end of long prompts, and the check of the HTTP host.
- **[Yasuhiro Matsumoto](https://github.com/mattn)**: streams that stay alive while a prompt is read.
- **[rekaXua](https://github.com/rekaXua)**: staging of uploads and decoding pools.
- **Dome C.**: the `--model-id` option.

## Code and ideas in the Windows port

- **[rekaXua](https://github.com/rekaXua/citron_windows)** ported Citri's Qwen4 engine to Windows (MIT). This port began from that work: building with RubyInstaller, mapping the model file, refusing a busy port, files that are deleted while open, and the limit of 2 GiB for a buffer. The portable package is adapted from theirs, too.
- **[Enigma LABZ](https://github.com/jarojarojaro-jaro/enigma-labz)** (jarojarojaro-jaro) made the tree of drafts and its test for Citri (MIT, [notice](licenses/enigma-labz.txt)). Ours is adapted from their patch.
- **[bgieta](https://github.com/bgieta-dev/citri-museglimmer15-rx7900xtx)** had the idea of drafting from the context when it repeats, with the first code for it. Their copy of the engine also keeps the conversation when a prompt is cancelled, which this one does in another way.
- **[qkkk8402](https://github.com/qkkk8402)** proposed to the original, independently, not to tokenize a whole conversation at every turn.

## Models and methods

- **Meta**: [Muse Glimmer 1.5 30B](https://huggingface.co/meta-models/Muse-Glimmer-1.5-30B-GGUF), its DFlash2 drafter and its image encoder (Apache 2.0). They are downloaded from Hugging Face and are not part of this repository.
- **Jian Chen, Yesheng Liang and Zhijian Liu**: [DFlash](https://arxiv.org/abs/2602.06036), the method of the drafter (ICML 2026).
- **[Unsloth](https://huggingface.co/unsloth/Muse-Glimmer-1.5-30B-GGUF)**: the quantized drafter that was used for most of the development, and the smaller quantizations that the engine also reads.

## Libraries and tools in the package

- **[llama.cpp and ggml](https://github.com/ggml-org/llama.cpp)**, by Georgi Gerganov and contributors (MIT): the tokenizer, the image encoder and the chat page. With them come **JSON for Modern C++** by Niels Lohmann, **Wuffs**, **xxHash** by Yann Collet, the matrix code of Mozilla's **llamafile**, and **Shaderc**, **SPIRV-Tools** and **glslang** by Google, LunarG, the Khronos Group and others. The chat page is made with **Svelte** and other npm packages; its llama logos are from ggml-org's **[llama-brand](https://github.com/ggml-org/llama-brand)** (CC BY-NC 4.0), and its fonts, **Llama Sans** and **Llama Mono**, come from the **Geist** project of Vercel (OFL 1.1).
- **[Ruby](https://www.ruby-lang.org)**, by Yukihiro Matsumoto and contributors, in the build of **[RubyInstaller](https://rubyinstaller.org)**, by Lars Kanis and contributors, with **OpenSSL**, **libffi**, **libyaml**, **zlib**, **GMP** and Mozilla's list of certificate authorities; and the gems **rack**, **rackup** and **webrick**.
- **[libwebp](https://chromium.googlesource.com/webm/libwebp)**, by Google.
- The run-time libraries of **GCC**, **mingw-w64** and **winpthreads**.

The package's `licenses` folder has the license of each one, down to the npm packages, and a list of what is where.

## Texts and references

- **[Strata](https://github.com/nicejunjie/Strata-rdna3)**, by Niko1221 and contributors, in the repository of nicejunjie (MIT): the frozen prompts of the benchmark.
- **[AMD GPUOpen](https://gpuopen.com)**: the articles on [occupancy](https://gpuopen.com/learn/occupancy-explained/) and on [matrix instructions of RDNA 3](https://gpuopen.com/learn/wmma_on_rdna3/), and the numbers of the sensors in the [Display Library](https://github.com/GPUOpen-LibrariesAndSDKs/display-library).
- **[LLVM](https://github.com/llvm/llvm-project)**: its AMDGPU code, for how the card hands out registers.

## The Windows port

**[mldixdev](https://github.com/mldixdev)** decided what to make, tested it in daily work and provided the PC. **Claude**, by Anthropic, wrote the code and the documents, and measured.
