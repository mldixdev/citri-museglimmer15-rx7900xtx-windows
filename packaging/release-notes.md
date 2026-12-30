Meta's Muse Glimmer 1.5 30B on one Radeon RX 7900 XTX with Windows 11: it writes 131 to 180 tokens a second with 2,000 to 178,000 tokens in the context, and reads 1,096 to 1,670.

**New since v0.3.6-windows.1**, mostly for coding agents:

- Another temperature, top-k or penalty no longer loads the model again. With 49,000 tokens in the context, the first text comes after 0.3 to 0.6 seconds instead of 15 to 16.
- A new conversation, or another subagent, with the same instructions and tools as an earlier one goes on from the end of them. With 12,000 tokens of them, the first text comes after 0.3 seconds instead of 2.7.
- When the memory for earlier conversations is full, all of them give up checkpoints before a whole one goes, so that the main conversation is not read again after its subagents. In a test with 2 GB for them, that saved reading 49,000 tokens, which took 31 seconds.
- A long conversation that goes on on another day is not read again, also when it was saved and restored.
- Short messages in long conversations are read sooner: with 50,000 tokens before them, 86 take 0.2 seconds instead of 0.4.
- `reasoning_effort` also takes `none` and `minimal`, which count as `low`, and `--enable-undeclared-tool-calls` passes on calls of functions that are not among the request's tools.
- `--enable-tolerant-tool-calls` understands more of the calls that the model writes a little wrong, and the log says why a request was refused.
- An answer that is not streamed also stops when its client leaves.

To update, unpack the new zip into a folder of its own and open its `start.cmd`. It uses the model that the old one downloaded.

An unofficial port of [Citri](https://github.com/kazuho/citri), by Kazuho Oku. Some of what is new comes from later versions of the original and from the people who sent changes to it. Everyone whose work is in it: [CREDITS.md](https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows/blob/main/CREDITS.md).

**You need** Windows 11, a Radeon RX 7900 XTX with Adrenalin (tested with 26.11.2 only) and Resizable BAR on, 21 GB of disk space, and 17.5 GB of the card's memory free.

**To start**, unpack `citri-museglimmer15-windows-x64.zip` into a folder of its own and open `start.cmd`. The first start downloads the model, 19.2 GB, and opens the chat. The files are not signed, so Windows warns: *More info*, *Run anyway*. The [README](https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows#readme) has the options, the limits and the measurements.

GitHub built this zip from the source at this tag. To check yours:

```
gh attestation verify citri-museglimmer15-windows-x64.zip --repo mldixdev/citri-museglimmer15-rx7900xtx-windows
```

or compare what PowerShell's `Get-FileHash citri-museglimmer15-windows-x64.zip` says with the `.sha256` file.
