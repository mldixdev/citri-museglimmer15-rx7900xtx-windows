# Citri for Muse Glimmer 1.5 on Windows

Meta's Muse Glimmer 1.5 30B on one Radeon RX 7900 XTX with Windows 11, fast enough for daily work with a coding agent.

This is an unofficial, experimental port of [Citri](https://github.com/kazuho/citri), the engine that Kazuho Oku wrote for this model and this card on Linux. It adds kernels for AMD's Windows driver, drafts that branch, drafts copied from the context, and a portable package. Please report problems [here](https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows/issues), not to Kazuho Oku.

| Tokens in the context | Reads, tokens/s | Writes, tokens/s |
| ---: | ---: | ---: |
| 2,000 | 1,659 | **180** |
| 24,000 | 1,670 | **163** |
| 59,000 | 1,490 | **166** |
| 112,000 | 1,292 | **131** |
| 178,000 | 1,096 | **136** |
| 324,000 | 863 | **105** |

These are measured with source code in the context and with the model's own sampling settings: [how it was measured](#how-it-was-measured). On the original's benchmark, with 59,000 tokens of context, it writes English at 160 ± 10 tokens/s and Python at 186 ± 17.

## Is it for me?

It runs **only on a Radeon RX 7900 XTX (24 GB)**, with this one model. You also need:

- Windows 11 (x64) and a CPU with AVX2.
- AMD Software: Adrenalin Edition, with Resizable BAR (Smart Access Memory) on. Tested with **26.11.2** only.
- 21 GB of disk space, and 17.5 GB of the card's memory free: close games and other models.

The code also accepts an RX 7900 XT with a smaller context, but nobody has tried that on Windows.

## Start

1. Download `citri-museglimmer15-windows-x64.zip` from [Releases](https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows/releases) and unpack it into a folder of its own.
2. Double-click `start.cmd`. Windows warns about programs that few people have downloaded: choose *More info* and *Run anyway*. The files are not signed. Where Smart App Control is on, Windows blocks them.
3. The first start downloads the model, 19.2 GB, and checks it. If the connection fails, it goes on by itself, or from where it was when you start it again.
4. The chat opens at <http://127.0.0.1:8080/>. Close the window to stop the server.

The model goes into the Hugging Face cache, `%USERPROFILE%\.cache\huggingface`, where other programs find it too. To use another disk, run `setx HF_HOME D:\huggingface` in a console before the first start, and open a new one.

To check that a zip was built by GitHub from this source: `gh attestation verify citri-museglimmer15-windows-x64.zip --repo mldixdev/citri-museglimmer15-rx7900xtx-windows`.

## Use it from other programs

The server speaks OpenAI's API at `http://127.0.0.1:8080/v1`, with any key and any model name. It takes tools, images (PNG, JPEG, WebP, GIF, BMP) and `reasoning_effort` (`low`, `medium`, `high`, `xhigh`), streams its answers, and answers only this PC unless you give it another address.

From a console, `citri.cmd` takes the options:

```
citri.cmd --help
citri.cmd --listen 9000
citri.cmd --listen --context-size 524288
citri.cmd --listen --cache-sessions 8 --cache-size 12288 --enable-tolerant-tool-calls
```

- The context is 262,144 tokens unless you say otherwise. 524,288 is the most that was tested; it takes 1.4 GB more of the card's memory.
- The last line is for agents: with more sessions in the cache, the main conversation does not have to be read again after a subagent, and calls that the model writes a little wrong are still understood.
- `--disable-vision` starts without images, and `--vision-device cpu` reads them without the card.
- Unless a request says otherwise, it uses the model's own settings: temperature 1, top-p 0.95 and top-k 64. Another temperature costs nothing. But with `temperature: 0`, another `top_k` or a penalty, the engine has to build its graphs again, which takes about 9 seconds each time that they change from one request to the next.

## What it does not do

- One answer at a time. Other requests wait.
- No forced tool calls (`tool_choice` is `auto` or `none`), JSON schemas, log probabilities or `logit_bias`.
- Other models or cards. The kernels are made for this model's INT4 file; [Unsloth's smaller quantizations](https://huggingface.co/unsloth/Muse-Glimmer-1.5-30B-GGUF) also load (`-m unsloth:UD-Q3_K_XL`), through the original's general kernels, and were not measured here.

## Does it compute the right thing?

Drivers compile the engine's shaders, and a mistake there does not show as an error: the model just writes worse. So the first start with each driver version reads a fixed text and compares 237 positions with known results, in about 3 seconds. If they differ, it says so and does not start.

The answers were compared with llama.cpp's on the same file. They are as good as llama.cpp's with a 4-bit K/V cache, which is what this engine has: about 1 % more perplexity than with 16 bits. See [the numbers](docs/how-it-got-fast.md#is-it-still-the-same-model).

To try a running server the way programs use it, for some minutes or for an hour, from the package's folder:

```
ruby\bin\ruby.exe engine\checks\server.rb http://127.0.0.1:8080
ruby\bin\ruby.exe engine\checks\soak.rb http://127.0.0.1:8080
```

## How it was measured

- **Card**: XFX Speedster MERC 310 Radeon RX 7900 XTX, 24 GB (RX-79XMERCB9), with its factory clocks and power limit: core up to 2,945 MHz, memory at 2,500 MHz. Under load it takes about 400 W, with the core at 2,617 to 2,682 MHz.
- **PC**: Windows 11 Pro (build 26300), Adrenalin 26.11.2 (driver 32.0.32029.2010), Ryzen 7 7800X3D, 64 GB of DDR5-6000, Resizable BAR on, and a 4K screen at 144 Hz on the same card.
- **Model**: Meta's INT4 file with Meta's DFlash2 drafter, as `start.cmd` downloads them. Temperature 1, top-p 0.95 and top-k 64, which are the model's own.
- **Text**: llama.cpp's source code fills the context. At each size, three questions about it get two answers each of up to 384 tokens, in two separate starts: twelve answers. The table has all their tokens over all their time.

How fast it writes depends on how predictable the text is: at 59,000 tokens, the twelve answers went from 148 to 184 tokens/s. You can [measure your own](docs/how-it-got-fast.md#measuring-it-yourself).

The whole story, with the reasons for each change and what did not work: **[How it got fast](docs/how-it-got-fast.md)**.

## Build it yourself

Git is all you need. The other tools are downloaded into a folder of your choice, each checked against its SHA-256, and nothing is installed in the system.

```powershell
git clone --recurse-submodules https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows
cd citri-museglimmer15-rx7900xtx-windows
.\packaging\toolchain.ps1 -Destination D:\citri-tools
.\packaging\build.ps1 -Toolchain D:\citri-tools
```

This compiles, runs the tests, and leaves the same package as in Releases in `build\release`. GitHub builds the releases [in the same way](.github/workflows/release.yml).

The engine is at the top of the repository, and Citri's core (the server, the prompt cache and the `citri` command) in [`core/`](core), both with the original's history. The original's own documentation is in [`docs/upstream/`](docs/upstream).

## Credits

- **Kazuho Oku** wrote Citri: the core and the engine for this model and card, on Linux.
- **rekaXua** ported Citri's Qwen4 engine to Windows. This port began from that work, and its package follows theirs.
- **Enigma LABZ** made the drafts that branch.
- **bgieta** made the drafts copied from the context.
- **Meta** made the model and its DFlash2 drafter.

Everyone else whose work is in here, with what it is: **[CREDITS.md](CREDITS.md)**.

The Windows port was made by [mldixdev](https://github.com/mldixdev), who decided, tested it in daily work and lent the card, with Claude (Anthropic), who wrote the code and measured.

MIT license, as the original: [LICENSE](LICENSE). The model has its own, Apache 2.0.
