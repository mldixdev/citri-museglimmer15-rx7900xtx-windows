Citri for Muse Glimmer 1.5 on Windows, @VERSION@

An unofficial, experimental port of Kazuho Oku's Citri
(https://github.com/kazuho/citri). It runs Meta's Muse Glimmer 1.5 30B on one
graphics card, the Radeon RX 7900 XTX. Please report problems with it at
https://github.com/mldixdev/citri-museglimmer15-rx7900xtx-windows
and not to Kazuho Oku.

Built from that repository's commit
@COMMIT@

WHAT YOU NEED

- Windows 11 (x64) and a CPU with AVX2.
- A Radeon RX 7900 XTX with AMD Software: Adrenalin Edition, and Resizable BAR
  (Smart Access Memory) on. Tested with Adrenalin 26.11.2 only.
- 21 GB of disk space, and 17.5 GB of the card's memory free, as Task Manager
  shows it.
- It was tested on a PC with 64 GB of memory only.

FIRST START

1. Unpack the zip into a folder of its own.
2. Double-click start.cmd. Windows warns about programs that few people have
   downloaded: "More info", then "Run anyway". Where Smart App Control is on,
   Windows blocks the program, because it is not signed; there is no way
   around it but turning that off, which cannot be undone in every version
   of Windows.
3. The first start downloads the model, 19.2 GB. If it is interrupted, start
   again: it goes on from there.
4. The chat opens in the browser at http://127.0.0.1:8080/. To stop the
   server, press Ctrl+C in its window or close it.

The model goes into the Hugging Face cache, %USERPROFILE%\.cache\huggingface,
where other programs find it too. For another disk, run this in a console
before the first start, with a folder of yours, and open a new one:

  setx HF_HOME D:\huggingface

FOR OTHER PROGRAMS

The server listens only to this PC. Its OpenAI-compatible address is
http://127.0.0.1:8080/v1, with any key. From a console in this folder,
citri.cmd takes the options:

  .\citri.cmd --help
  .\citri.cmd --listen 9000 --context-size 524288
  .\citri.cmd --listen --cache-sessions 32 --cache-size 12288

The context is 262,144 tokens unless you choose another; 524,288 is the most
that was tested. With an agent, more cached sessions keep the main
conversation while a subagent works.

IF SOMETHING FAILS

- "port 8080 is in use": another program has it, llama.cpp's server for one.
  Close it, or start from a console with: .\start.cmd --listen 9000
- "GPU memory is full" or a smaller context than asked for: close games,
  browsers with video and other models.
- Slower than the README says: the same, or another graphics driver.
- To see whether a running server does what programs need, in a few minutes,
  double-click check.cmd. From a console, .\check.cmd 9000 takes another port,
  .\check.cmd soak keeps the server busy for an hour, and .\check.cmd speed
  --text FOLDER measures it with a folder of source code.

When you report a problem, include the text of the window, this file's version,
the version of Adrenalin and the options you used.

CREDITS AND LICENSES

CREDITS.txt names everyone whose work is in this package. Citri and this port
are under the MIT license; licenses\ has it, with those of everything else.
The model's files are not part of the package: Meta publishes them under the
Apache 2.0 license.
