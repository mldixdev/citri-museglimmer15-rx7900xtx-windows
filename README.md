# Citri for Muse Glimmer 1.5 on Windows

Meta's Muse Glimmer 1.5 30B on one Radeon RX 7900 XTX with Windows 11, fast enough for daily work with a coding agent.

This is an unofficial, experimental port of [Citri](https://github.com/kazuho/citri), the engine that Kazuho Oku wrote for this model and this card on Linux. It is based on version 0.3.6, and adds kernels for AMD's Windows driver, drafts that branch or are copied from the context, and a portable package. (A draft is a guess at the next tokens, which the model then checks.) The original has had branching drafts of its own since 0.3.7, and most of what it has added since then, such as answering several requests at a time, is not here. Please report problems [here](https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows/issues), not to Kazuho Oku.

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
- 21 GB of disk space, and 17.5 GB of the card's memory free, as Task Manager shows it: close games and other models. The first start does not download the model with less than 16.4 GB free. Later ones with less make the context smaller, and say so, or do not start if there is far too little.
- Memory of the PC: it was tested with 64 GB only. The server keeps up to 4 GB of earlier conversations there.

The code also accepts an RX 7900 XT with a smaller context, but nobody has tried that on Windows.

## Start

1. Download `citri-museglimmer15-windows-x64.zip` from [Releases](https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows/releases) and unpack it into a folder of its own.
2. Double-click `start.cmd`. Windows warns about programs that few people have downloaded: choose *More info* and *Run anyway*. The files are not signed. Where Smart App Control is on, Windows blocks them.
3. The first start downloads the model, 19.2 GB, and checks it. If the connection fails, it goes on by itself, or from where it was when you start it again.
4. The chat opens at <http://127.0.0.1:8080/>. Close the window to stop the server.

The model goes into the Hugging Face cache, `%USERPROFILE%\.cache\huggingface`, where other programs find it too. To use another disk, run `setx HF_HOME D:\huggingface` in a console before the first start, and open a new one.

To check that a zip was built by GitHub from this source, with [GitHub's command-line tool](https://cli.github.com) and an account there: `gh attestation verify citri-museglimmer15-windows-x64.zip --repo mldixdev/citri-museglimmer15-rx7900xtx-windows`. Without it, compare what PowerShell's `Get-FileHash citri-museglimmer15-windows-x64.zip` says with the `.sha256` file in Releases.

## Use it from other programs

The server speaks OpenAI's API at `http://127.0.0.1:8080/v1`, with any key and any model name. It takes tools, images (PNG, JPEG, WebP, GIF, BMP) and `reasoning_effort` (`low`, `medium`, `high`, `xhigh`; `none` and `minimal` count as `low`, because the model always reasons), streams its answers, and listens only to this PC unless you give it another address. There is no password: with another address, anyone who reaches it can use the server.

From a console in the package's folder, `citri.cmd` takes the options:

```
.\citri.cmd --help
.\citri.cmd --listen 9000
.\citri.cmd --listen --context-size 524288
.\citri.cmd --listen --cache-sessions 32 --cache-size 12288 --enable-tolerant-tool-calls
```

- The context is 262,144 tokens unless you say otherwise. 524,288 is the most that was tested; it takes 1.4 GB more of the card's memory.
- The last line is for agents: with more sessions in the cache, which may take 12 GB of the PC's memory, the main conversation does not have to be read again after a subagent, and calls that the model writes a little wrong are still understood. A new conversation, or another subagent, with the same instructions and tools as an earlier one goes on from the end of them. The model's chat format begins with the date; a long conversation that goes on on another day keeps the one it began with, because with a new date all of it would have to be read again. If your agent answers calls of functions that are not among the request's tools, as when it loads some of them on demand, add `--enable-undeclared-tool-calls`. The arguments of such a call are all strings, because their types are not known; without the option, the call arrives as text.
- `--disable-vision` starts without images, and `--vision-device cpu` reads them without the card.
- Unless a request says otherwise, it uses the model's own settings: temperature 1, top-p 0.95 and top-k 64. Requests can change them, `temperature: 0` and penalties included, without making the next one wait.

## What it does not do

- One answer at a time. Other requests wait.
- No forced tool calls (`tool_choice` is `auto` or `none`), JSON schemas, log probabilities or `logit_bias`.
- Other models or cards. The kernels are made for this model's INT4 file; [Unsloth's smaller quantizations](https://huggingface.co/unsloth/Muse-Glimmer-1.5-30B-GGUF) also load (`-m unsloth:UD-Q3_K_XL`), through the original's general kernels, and were not measured here.

## Does it compute the right thing?

Drivers compile the engine's shaders, and a mistake there does not show as an error: the model just writes worse. So the first start with each driver version reads a fixed text and compares 237 positions with known results, in about 3 seconds. If they differ, it says so and does not start.

The model's probabilities for the same texts were compared with llama.cpp's on the same file, in pieces of 2,048 tokens. They are about as good as llama.cpp's when it keeps its K/V cache in 4 bits, as this engine does in its full-attention layers: about 1 % more perplexity than with 16 bits. See [the numbers](docs/how-it-got-fast.md#is-it-still-the-same-model).

To try a running server the way programs use it, for some minutes or for an hour, from the package's folder:

```
.\check.cmd
.\check.cmd soak
```

Both take the server's port, if it is not 8080: `.\check.cmd 9000`.

## How it was measured

- **Card**: XFX Speedster MERC 310 Radeon RX 7900 XTX, 24 GB (RX-79XMERCB9), with its factory clocks and power limit (core up to 2,945 MHz, memory at 2,500 MHz) and its fans at about 3,500 rpm. Under load it takes about 400 W. While it writes, the core runs at 2,617 to 2,682 MHz and the memory at 2,487. While it reads, the core runs at 2,590 to 2,664 MHz, the driver lowers the memory to 1,538, and the hottest point of the chip is at about 85 °C.
- **PC**: Windows 11 Pro (build 26300), Adrenalin 26.11.2 (driver 32.0.32029.2010), Ryzen 7 7800X3D, 64 GB of DDR5-6000, Resizable BAR on, and a 4K screen at 144 Hz on the same card.
- **Model**: Meta's INT4 file with Meta's DFlash2 drafter, as `start.cmd` downloads them. Temperature 1, top-p 0.95 and top-k 64, which are the model's own, and `reasoning_effort` low.
- **Server**: a context of 524,288 tokens and eight cached sessions.
- **Text**: llama.cpp's source code fills the context. At each size, three questions about it get two answers each of up to 384 tokens, in two separate starts: twelve answers. The table has all their tokens over all their time. Each size is read on top of the one before, and the reading speed is that of the new part.

How fast it writes depends on how predictable the text is: at 59,000 tokens, the twelve answers went from 148 to 184 tokens/s. You can [measure your own](docs/how-it-got-fast.md#measuring-it-yourself).

The whole story, with the reasons for each change and what did not work: **[How it got fast](docs/how-it-got-fast.md)**.

## Build it yourself

Git is all you need. Clone into a folder with a short name, since some of llama.cpp's files have names so long that they pass Windows' limit of 260 letters in others. The tools are downloaded into a folder of your choice, each checked against its SHA-256, and nothing is installed in the system. (`-ExecutionPolicy Bypass` lets Windows run these scripts this once.)

```powershell
git clone --recurse-submodules https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows
cd citri-museglimmer15-rx7900xtx-windows
powershell -ExecutionPolicy Bypass -File packaging\toolchain.ps1 -Destination D:\citri-tools
powershell -ExecutionPolicy Bypass -File packaging\build.ps1 -Toolchain D:\citri-tools
```

This compiles, runs the tests, and leaves in `build\release` the same package as in Releases. GitHub builds the releases [in the same way](.github/workflows/release.yml).

The engine is at the top of the repository, and Citri's core (the server, the prompt cache and the `citri` command) in [`core/`](core), both with the original's history. The original's own documentation is in [`docs/upstream/`](docs/upstream).

## Credits

- **Kazuho Oku** wrote Citri: the core and the engine for this model and card, on Linux.
- **rekaXua** ported Citri's Qwen4 engine to Windows. This port began from that work, and its package follows theirs.
- **Enigma LABZ** made the tree of drafts that this port adapts.
- **bgieta** brought drafts copied from the context to Citri.
- **Meta** made the model and its drafter, whose method, DFlash 2, is by **Inco AI**.

Everyone else whose work is in here, with what it is: **[CREDITS.md](CREDITS.md)**.

The Windows port was made by [mldixdev](https://github.com/mldixdev), who decided what to make, tested it in daily work and provided the PC, with Claude (Anthropic), who wrote the code and measured.

MIT license, as the original: [LICENSE](LICENSE). The model has its own, Apache 2.0.
