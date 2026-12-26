# How it got fast

This is the reasoning behind the Windows port: what held it back at each step, how that showed, what changed and what it gave, including what did not work and our own mistakes. The numbers of the first section were measured for this release, and you can [measure your own](#measuring-it-yourself). So were those on the quality of the answers. The ones in the steps come from development notes and are there to explain them.

## Where it started and where it is

Tokens per second, with the same model files, texts and questions, on the same PC:

| Tokens in the context | llama.cpp reads | writes | First version reads | writes | This version reads | writes |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 2,000 | 657 | 78 | 733 | 141 | 1,659 | **180** |
| 24,000 | 711 | 75 | 715 | 130 | 1,670 | **163** |
| 59,000 | 610 | 72 | 656 | 120 | 1,490 | **166** |
| 112,000 | 492 | 58 | 586 | 101 | 1,292 | **131** |
| 178,000 | 385 | 61 | – | – | 1,096 | **136** |
| 324,000 | – | – | – | – | 863 | **105** |

A round, which is a draft and its check, takes 29.7 ms in the first version and 24.2 in this one at 2,000 tokens, and 32.4 and 26.4 at 112,000. The rest of the difference is in how many tokens a round gives: 4.2 and 4.3, 3.3 and 3.5.

llama.cpp is here as the starting point: its code is also in this engine, where it turns text into tokens and reads images. It runs nearly any model on nearly any computer. This engine runs one model on one card, and that is why it can be faster at it.

On the original's own benchmark, 59,253 and 59,256 tokens of Strata's frozen prompts and 256 more for each of 40 seeds:

| Text | Reads | Writes | The original's table (Linux) |
| --- | ---: | ---: | ---: |
| English | 1,600 | 159.7 ± 9.8 | 1,321 and 135.5 ± 11.6 |
| Python | 1,594 | 186.2 ± 16.9 | 1,332 and 158.1 ± 14.2 |

The last column is not the same measurement: there, the card was limited to 327 W, and here it takes 400.

## The one fact that explains most of it

Writing a token means reading nearly all of the model's 15.7 GB from the card's memory. This card reads its memory at about 900 GB/s, so one token at a time cannot pass 60 tokens a second, however good the code is.

There are two ways out, and everything below belongs to one of them:

1. **Check several tokens in one pass over the weights.** A small second model, Meta's DFlash2 drafter, proposes the next tokens, and the large one checks all of them at once. The answer is what the large model would have written alone; only the time changes.
2. **Lose no time beside reading the weights**: compute while they arrive, and keep the work between passes short.

Citri already did both on Linux, with Mesa's RADV driver. AMD's Windows driver has another shader compiler, and code that is fast with one can be slow, or wrong, with the other.

## Step by step

The times in this section were measured while the port was made (Radeon RX 7900 XTX, Adrenalin 26.11.2, a context of 2,000 tokens unless it says otherwise). A *round* is a draft and its check.

### 1. It ran, and never accepted a draft

The engine started on Windows after the changes that rekaXua's port of the Qwen4 engine had shown to be necessary: mapping the model with Windows' own functions, opening files in binary mode, keeping each buffer within the driver's limit of 2 GiB. The drafter's buffer was above that limit, so it now reads the output matrix that the large model already has in memory, which also saves 0.65 GiB.

The text was good, but none of 281 drafts was accepted. The cause was in the kernel that checks sixteen tokens. It exchanged values between threads inside a condition that only half of the threads entered. Vulkan leaves the result of that undefined. RADV happens to give the expected value, and AMD's Windows driver something else. With the exchange outside the condition, a round gave 3.3 tokens instead of one: 115 tokens/s in a short context.

### 2. Reading at half the speed

Prompts were read at 700 tokens/s, half of what the same card does on Linux. The driver's own statistics for the kernels (`VK_AMD_shader_info`) showed why: the kernel that multiplies the weights used all 256 registers and spilled more to memory, because the compiler had not unrolled a loop of two iterations. Writing the two iterations out with a macro, and giving this driver tiles of 64 rows, took a batch of 512 tokens from 745 to 363 ms: 1,475 tokens/s.

### 3. A tree instead of a chain

A chain of drafts is lost from its first wrong token on. Checking sixteen tokens costs little more than checking eight, since both read the same weights once. So the drafter's proposals now form a tree: where it is sure, one long branch, and where it hesitates, several. One pass checks all of it, each token seeing only its own branch.

The method and much of the code are Enigma LABZ's. Before adopting it, the drafter's proposals for fifteen texts were recorded, and different rules tried on them without the card. Sampling the branches at random, the textbook way at temperature 1, was no better than taking the likeliest. The tree writes 9 to 13 % faster up to 54,000 tokens of context and about 5 % faster at 184,000.

### 4. Kernels of its own for this driver

In a profile of one check, 25 of 28 ms were products with the weights. The kernels were rewritten one by one in a bench that runs a single kernel on the real weights and compares its output with the old one's. What made a difference:

- **All waves of a kernel must fit on the card at once.** The card gives priority to the oldest waves, so when more are waiting, the last ones finish alone while the memory idles. That tail, and not the bandwidth, was what was lost. The new kernels use fewer, wider waves.
- **One load in flight per wave, each step in a block of its own.** Asking for more in advance was slower: the compiler reorders and chains the loads. A condition that is always true, but that it cannot know, keeps the steps apart.
- **Activations in vectors of four words** instead of one at a time: a quarter of the loads.
- **The drafter's fifteen proposals are scored at once.** Before, one round in five needed a second pass.

Checking sixteen tokens went from 24.3 to 21.3 ms, and a round from 28.6 to 24.9 ms.

### 5. What was between the products

Normalizing used one compute unit per token and spent its time adding across threads. Giving each thread a block of 32 values took 0.5 ms off a check. The attention kernels now read the K/V matrices straight into matrix registers, and one kernel, instead of two, merges their parts and prepares the next product. That took off another 0.6 ms in a short context and 1.5 ms at 65,000 tokens. A round takes 23.9 ms in a short context, and 26.0 instead of 27.9 at 118,000 tokens.

### 6. Reading again, now with a full context

Reading slowed down as the context filled: 920 tokens/s at 118,000 tokens. The attention kernel for prompts needed 199 registers, which leaves room for eight waves in a compute unit. A new one leaves room for sixteen, and one thread now unpacks the 4-bit weights for four waves. Reading is 17 % faster in a short context and 34 % faster at 200,000 tokens.

### 7. Text that is already in the context

An agent that edits a file often writes again what it has just read. When the last eight tokens appear earlier in the context, the fifteen that followed them there are now the draft, without running the drafter. Rewriting a file of 160 lines went from 210 to 530 tokens/s. The idea and the first code are bgieta's. Other text stays as it was.

### 8. The time before the answer

In a real session of a coding agent (27 requests, up to 140,000 tokens), 4.9 s went into turning the conversation into tokens again and again. Only what is new is tokenized now: 0.3 s. qkkk8402 proposed the same to the original on their own.

## Is it still the same model?

Speed that changes the answers is worth nothing, so each step was compared with llama.cpp running the same file. This is the comparison for this release, where the ranges are four ways to compute the same: one token at a time, in checks of eight or of sixteen, and in the branches of a tree.

| 4,092 positions of each text | llama.cpp, K/V in 16 bits | llama.cpp, K/V in 4 bits | This engine |
| --- | ---: | ---: | ---: |
| C++ code: perplexity | 2.037 | 2.057 | 2.026 to 2.071 |
| C++ code: KL divergence from the first column | | 0.034 | 0.032 to 0.038 |
| C++ code: the same token comes first | | 97 % | 96 % |
| English documentation: perplexity | 3.869 | 3.909 | 3.913 to 3.936 |
| English documentation: KL divergence from the first column | | 0.019 | 0.020 to 0.021 |
| English documentation: the same token comes first | | 95 % | 95 % |

Perplexity says how surprised the model is by a text, and the KL divergence how far its probabilities are from those of the first column: less is better. This engine keeps the K/V of the full-attention layers in 4 bits, as the original does, and that is where the difference comes from. When llama.cpp keeps its own in 4 bits, it moves away from itself by as much. It costs about 1 % of perplexity, and a long context takes half the memory that it does with 8 bits.

Two more comparisons go with the engine:

- **At the start, on your card.** The first time with each driver, a fixed text is read and 237 positions are compared with known results, which takes about 3 seconds. Single tokens, chains of each length and trees count separately, since a driver may get one kernel of many wrong. A token that comes out different counts by how clearly it should have won: llama.cpp and this engine agree on 226 of the 237, and at the other 11 the best two tokens are nearly tied. It was tried on four copies of the engine that were broken on purpose, two of them with the failures described on this page, and none of them starts.
- **In the tests.** The new kernels for normalizing, for attention and for reading prompts run beside those that they stand for, and must give the same.

## What did not work

- **Fewer registers for full attention** (243 to 225, so that more waves fit): no gain. That kernel was not held back by the number of waves. The one of step 6 was.
- **Sampling the tree without replacement**: more code, the same tokens per round.
- **An event after each dispatch**, which bgieta measured as 8 to 9 % faster with RADV: nothing on Windows.
- **Skipping attention blocks of zero weight**: there are none.
- **Asking for the weights further in advance**, staggering the waves, larger exchanges between threads: slower.

## Mistakes we made

- **A fast kernel that was wrong.** The first version of the new normalization gave other results in each run. The bench had only looked at the last pass and had loaded the kernel in another way than the engine: there, the driver ran it with waves of 64 threads instead of 32, and half of each row was missing. Since then, every new kernel is compared in all passes, as the engine loads it, and with the logits of the whole model.
- **A blue screen.** A bench passed the parameters of one kernel to another, a loop ran half a million times, and Windows stopped. Benches now check their parameters, and the first pass of a new kernel runs alone.
- **A bit that changed.** Two identical runs differed once in a while. It was the memory of the test PC, not the card: repeat a comparison before blaming the code.

## The driver's particulars

For anyone who writes Vulkan compute shaders for this card on Windows:

- A buffer cannot be larger than 2 GiB (`maxBufferSize`).
- A workgroup runs in one compute unit, not in a pair of them. With 512 threads, it has at most 192 registers for each.
- Threads that are inactive in a branch give undefined values to `subgroupShuffle`. Shuffle outside of it.
- A kernel that needs waves of 32 threads has to ask for them (`VkPipelineShaderStageRequiredSubgroupSizeCreateInfo`). Otherwise it may get 64.
- The compiler drops NaN in floating-point code. A guard that writes NaN must write its bits.
- Short loops are not always unrolled. If a kernel uses 256 registers or scratch memory, look there first.
- The free memory that `VK_EXT_memory_budget` gives leaves out what other programs use. Windows' performance counters have it.

## Measuring it yourself

```powershell
# In a checkout with the submodule, with the server running:
ruby benchmarks/depth.rb http://127.0.0.1:8080 --depths 2000,26000,54000,118000,184000 --output mine.json
ruby benchmarks/gpu_sensors.rb sensors.csv      # clocks, power and temperatures, in another console

# The original's benchmark: 59,253 tokens of Strata's frozen prompts, 20 seeds
ruby bin/citri-bench dflash --prompt python
ruby bin/citri-bench dflash --prompt english

# Whether the server does what programs need, and still does after an hour
ruby checks/server.rb http://127.0.0.1:8080
ruby checks/soak.rb http://127.0.0.1:8080
```

The package has these scripts, too: in its folder, `ruby\bin\ruby.exe engine\benchmarks\depth.rb --text FOLDER` takes a folder of yours with source code, as llama.cpp's is only in a checkout.

The conditions are [those in the README](../README.md#how-it-was-measured). In the first table, llama.cpp is its official Vulkan build b13714 with flash attention, K/V in 8 bits, a context of 262,144 tokens and the best of `--spec-draft-n-max` 2, 4 and 8 for these questions, which is 2. The first version is this repository's commit b3ab666. Both versions have a context of 524,288 tokens, and all three use the same two files, Meta's INT4 model and its drafter. Each was started twice, in turns.
