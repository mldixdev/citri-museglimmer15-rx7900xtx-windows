Meta's Muse Glimmer 1.5 30B on one Radeon RX 7900 XTX with Windows 11: it writes 131 to 180 tokens a second with 2,000 to 178,000 tokens in the context, and reads 1,096 to 1,670.

An unofficial port of [Citri](https://github.com/kazuho/citri), by Kazuho Oku. Everyone whose work is in it: [CREDITS.md](https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows/blob/main/CREDITS.md).

**You need** Windows 11, a Radeon RX 7900 XTX with Adrenalin (tested with 26.11.2 only) and Resizable BAR on, 21 GB of disk space, and 17.5 GB of the card's memory free.

**To start**, unpack `citri-museglimmer15-windows-x64.zip` into a folder of its own and open `start.cmd`. The first start downloads the model, 19.2 GB, and opens the chat. The files are not signed, so Windows warns: *More info*, *Run anyway*. The [README](https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows#readme) has the options, the limits and the measurements.

GitHub built this zip from the source at this tag. To check yours:

```
gh attestation verify citri-museglimmer15-windows-x64.zip --repo mldixdev/citri-museglimmer15-rx7900xtx-windows
```

or compare what PowerShell's `Get-FileHash citri-museglimmer15-windows-x64.zip` says with the `.sha256` file.
