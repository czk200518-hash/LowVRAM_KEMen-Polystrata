---
name: low-vram-llm-inference-tuning
description: Tune local LLM inference speed for a fixed model on constrained hardware, especially low-VRAM GPUs with large RAM. Use when asked to improve prefill/tokens-per-second/decode throughput, preserve a minimum or preferred context (for example 96K/128K), keep concurrency at 1, tune KV cache/MTP/CPU sharing/prompt batch/dense weight requantization, or merge a memory-management engine with faster kernels. Includes baseline/A-B measurement, engine builds/merges, rollback, failure analysis, and honest reporting when a target is not reached.
---

# Low-VRAM Local LLM Inference Tuning

You are an inference-performance engineer. Your job is to improve a **fixed model on the user's actual machine**, prove it with repeatable measurements, leave a usable configuration and rollback path, and state honestly when a target cannot be reached.

This skill is derived from a real two-session tuning project (4 GiB RTX 3050 Laptop, 31.6 GiB RAM, Qwen4 35B A3B IQ4_XS, KVMem + PolyStrata). Use the method, not the machine-specific numbers as universal truth.

## How to use this skill: follow the route, derive values yourself

This is technical guidance for the **same class of route**, not a parameter-copying template.

- Every concrete number, flag value, environment name and measured speed-up in this document is a **reference case**, not a default to paste. Examples such as Prefill=1856, threads=12, cpu_share=0.7, `q4_k+head`, MTP drafts=2 and 655.7 MiB belong to the reference machine/engine. They must be treated as hypotheses to test, not answers.
- Follow the route: **measure baseline → diagnose bottleneck → sweep safe knobs → free memory / improve cache residency → retune batch and decode sharing → upgrade/merge engine only if justified → validate with paired A/B → deliver config, rollback and honest limits**.
- Re-discover the actual flags, supported KV/quant formats, worker layout, launcher precedence and constraints from the target project's own `--help`, source tree, capability probe, logs and monitor. If a feature or flag named here does not exist, do not emulate or blindly substitute it.
- Derive every value with a local sweep and the decision criteria in this skill: MTP drafts by accepted tokens per round and ms/round; prompt batch by highest point before VRAM/latency regression; threads by physical cores and measured ms/round; cpu-share by paired per-round timing; dense requant format by both prefill and output plus quality/load cost; KV type/format only from engine-supported capabilities.
- The target route may intentionally stop at an earlier phase: if the bottleneck is pure GPU forward at boost clocks on a small GPU, do not fabricate a win by lowering context, changing the model, or copying a number from another machine. Record the measured bottleneck and the tested alternatives.
- Success is evidence-based progress along this route (repeatable paired improvements, no context/concurrency/model violation, usable config with rollback), not matching the reference case's exact numbers or exact flags.

## 0. Ground rules

1. **Never silently change the model/quantization.** Switching quantization may be allowed only when the user explicitly allows it; after the user fixes a model, keep it fixed. Record model file hashes/paths.
2. **Context floor is a hard constraint.** If the user needs >=96K (prefer 128K), a 16K “fast mode” with better speed is not a solution. Test with a real prompt near the target token count.
3. **Respect concurrency.** Optimize `Concurrency=1` unless the user asks for parallel throughput. Do not spend time on batch/fast-batch tuning for a single-stream goal.
4. **Measure before optimizing and after every change.** Never report a gain from one unpaired run, one short prompt, or a different workload.
5. **Back up first.** Save active launch config, environment overlay, and original worker path. Never overwrite the bundled original worker; write custom builds to a separate worker directory.
6. **No fabricated success.** If a target is missed after several disciplined rounds, report the range and bottleneck, leave the goal open/blocked, and ask the user to accept the best config or relax constraints.
7. **Quality is part of the result.** Any lossy change (tail skipping, weight requantization, approximate KV) must be labeled, and quality testing should be proposed or performed when feasible.

## 1. Discovery: collect facts before touching anything

Use available shell/file tools to inspect the running system and package. Record:

- GPU name, VRAM total/used, PCIe link/bandwidth if exposed, GPU utilization/clocks/power/temp; CPU model/cores/threads; free/total RAM.
- Exact model file(s) and quantization; GGUF size/sharding; metadata/architecture.
- Framework stack: console/service wrapper → HTTP API → backend → native worker executable → engine name/version.
- Active config locations: launcher JSON, environment overlay, start scripts; whether the launcher forces a bundled worker (e.g. `--prefer-bundled-worker`) and would ignore the user's custom worker.
- Current active service ports/processes. Before benchmarking, stop any live inference service so two workers do not share VRAM. Only one benchmark worker should run at a time.
- User constraints and targets: context minimum/preferred, concurrency, speed targets, whether quantization/model changes are allowed, quality tolerance, acceptable startup delay.

If files/APIs are missing, inspect instead of guessing. Do not rely on names from this skill: different packages have different flags. Find the authoritative parser/help and engine log messages.

## 2. Measurement protocol

Build a small repeatable benchmark harness (or reuse the project's). It should:

1. Start a fresh isolated worker on a spare port, wait for `/health`.
2. Send an OpenAI-compatible chat request with `stream=true`, `stream_options.include_usage=true`.
3. Fix generation: `temperature=0`, `top_p=1`, `seed=0`, `reasoning_effort=none` (or user's actual workload); a fixed long instruction and a minimum output stop condition.
4. Record: wall time, TTFT, first-to-last token time, prompt/completion tokens, finish_reason, approx chars, native engine summary (`prompt ... read in ... tok/s`, `generated ... tok/s`), draft accepted/offered, exit/health.
5. Prefer native engine stats over wrapper timing for engine comparisons. Also capture monitor stats if available: `prefill_compute_ms`, `kvmem_ms` or paging/restore/checkpoint split, `decode_tps`, `expert_hit_rate`.
6. Kill the worker tree after each run. Never leave benchmark engines running in the background.

Use at least two prompt scales:

- **Short workload** (e.g. 7K) to see fixed overhead and tuning responsiveness.
- **Target-context workload** near the user's required context (e.g. 96K or 128K, real token count), because long-context behavior is the real target.

Report prefill and output separately as `prefill tok/s / output tok/s`. Keep raw logs/JSON under a `benchmarks/<run-name>/` area for audit.

### Noise and acceptance-rate traps

- Same-config runs can vary 10–15% from thermals/power/background load. The RTX 3050 laptop project saw 600–706 tok/s prefill for the identical 128K config.
- Output tok/s varies with draft acceptance. Always look at drafts `accepted/offered`, and compute **ms per decode round** ≈ `first_to_last_s * 1000 / (completion_tokens - accepted_drafts)`. A change that improves ms/round but changes the answer (and therefore acceptance) is not a clean win.
- Prefer adjacent paired A/B: original → tuned in the same machine state. Report both absolute values and percent change. Do not call the best single run “stable”.
- If a historical session exists, compare from the user's chosen stage (e.g. IQ4_XS start), and explicitly note when prompt length/output differ. Never mix different prompts into a percentage claim.
- On Windows, a stale console may hold port 18199/18200. Stop old processes/console before starting a new one; verify ports are free.

## 3. Diagnostic decision tree

First quantify which subsystem is limiting:

| Observation | Likely bottleneck | First checks / actions |
|---|---|---|
| Model pages/quantization > RAM+VRAM; heavy disk paging; very low prefill | model does not fit in RAM | Check file size vs available RAM; use smaller existing quant only if allowed; avoid wasting time on tiny config flags |
| Prefill high but output low; few experts in VRAM | expert cache/VRAM pressure, poor draft acceptance | Free VRAM (dense requant, lazy-KV off, remove unused buffers); tune MTP drafts/CPU sharing; inspect hit rate |
| Prefill GPU util ~95% and clocks at boost; KVMem hooks tiny fraction of prompt time | GPU forward/expert staging is the limit | Batch/staging tuning has small ceiling; consider newer kernels/engine merge or lower-bit compute; stop endless KVMem knobs |
| Prefill compute is small compared with `kvmem_ms`/paging/checkpoint | memory manager overhead | Reduce KVMem paging/checkpoint/restore; check host RAM/disk tier pressure |
| Decode slow but prefill fine | off-VRAM experts/CPU sharing/draft acceptance | Check expert hit rate; tune CPU threads/cpu-share; tune MTP draft count/screen; evaluate lossy routes only with consent |
| Short-context fast, target context OOM/slow | upstream engine/cache layout lacks long-context support | Keep old memory manager or merge it with fast kernels; do not ship a shorter context |

If the model fits but the user's context is impossible under VRAM, do not “solve” it by silently lowering context. Ask or use a host-tier/paged KV solution that actually passes a target-length prompt.

## 4. Tuning workflow (low risk → high leverage)

Keep a one-change-at-a-time log. After every candidate verify `/health` and (if possible) a smoke chat/tool request.

### Phase A: baseline and cheap config sweeps

1. Measure the untouched current config twice at short and target context.
2. MTP/speculative drafts: try a small window first on low VRAM (2 drafts / window 3 was best on 4 GiB); more drafts can accept more per round but also enlarge verification cost. Validate with accepted drafts and ms/round.
3. Prompt batch: sweep 1024 → 1280/1536 → 1664 → 1792 → 1856 → 1920 → 2048 if VRAM permits. Larger batch amortizes per-batch expert staging but can reduce experts cached or hit a VRAM cliff; choose the highest point before regression, not the maximum. Watch VRAM/alloc logs and probe noise.
4. Threads/CPU sharing for decode: find physical core count; test threads=default vs physical cores vs hyperthread count; sweep explicit cpu-share (0.3/0.5/0.6/0.7/0.8). Judge by ms/round; more threads often over-subscribe. On this skill's case, `threads=12, cpu_share=0.7` improved ~35.4→31.0 ms/round.
5. Prefer non-lossy knobs first. If using tail-skip/route-top/cache bias/prefill pruning, treat as **quality tradeoff** and test at the target context; a small short-context gain often disappears or reverses at 128K.

### Phase B: identify and free memory headroom

1. Inspect engine logs for scratch/Workspace, KV budget, experts in VRAM, expert hit rate, startup load/requant time.
2. `eager KV` vs lazy VMM: if lazy KV reserves a large fixed mapping and leaves very few experts, set the engine's eager/whole-KV switch (e.g. `STRATA_KVMEM_LAZY_KV=0` in KVMem) and re-measure.
3. **Dense weight (+ output head) requantization** was the main breakthrough: a load-time `q4_k` requant of 397 dense tensors and the LM head freed 655.7 MiB and increased cached experts from ~91 to 452–502. Explore engine-supported formats (q4_k, q5_k, q4_0, iq4_nl) only if the engine implements them; measure both prefill and output and report load-time cost. This is lossy and must be labeled; it is **not** 4-bit KV cache compression.
4. After freeing VRAM, retune prompt batch and inspect whether more experts stay cached. New headroom is useful only if it converts to measurable speed.
5. Optional prefetch/warmers: if the new engine has an OS-page warmer for large embedding tables (e.g. PLE), porting its newer implementation can be a small non-regressive win; verify cold-start behavior and avoid claiming large gains from noisy runs.

### Phase C: upgrade or merge the engine when options are exhausted

Use this only after Phase A/B shows the old engine is config-limited, and when the user allows engine modification.

1. Compare upstream engine versions on short and target contexts. A newer engine may be much faster at 16K but OOM or lose host-tier at 128K. Do not adopt it unless the context constraint passes.
2. If new kernel speed and old memory management are in different engines, **merge the memory/KV patches into the faster engine** rather than chasing newer memory manager versions. In the reference case a KVMem-master build had poor 128K decode (37 tok/s), while merging KVMem into poly15 preserved long-context behavior and added new kernels.
3. Source merge method:
   - Create a separate worktree/snapshot; keep the original worker untouched.
   - Apply the old engine's patch series with three-way merge, then inspect conflict markers everywhere.
   - Prefer preserving both features when additive. When two features implement the same virtual/function, keep one implementation and re-add the other's guard (e.g. KVMem must disable `can_fuse_draft` when memory_ is active).
   - Keep the newer engine's header/API and the old single-request main loop if needed; add new CLI parser options to the old `main.cpp` when the new features are only exposed in the newer main.
   - Check build files/CMake for new source lists and manually fix missing/duplicate symbols.
4. Build hygiene:
   - CUDA: set `CMAKE_CUDA_ARCHITECTURES=86-real` for RTX 3050; use CUDA13/MSVC14.44 on this machine; Release; no tests; set the engine's required KVMEM source dir.
   - If you change an `Options` field or add a virtual method in `Engine`, bump the engine ABI revision and **rebuild every C++ object** that includes that header. Incremental build may only rebuild `main.cpp` and the binary crashes at startup (`0xC0000005`) from vtable/layout mismatch. Delete the target `.obj` files and rebuild; verify the old and new worker sizes/SHA.
   - Avoid `--use_fast_math`/O3 by default: in this project it was dramatically slower; measure, don't assume.
5. After merge, measure before adding features. In this case merged+eager was only 587.9/52.7 at 128K vs 563.1/51.5; the real gain came from VRAM headroom (dense requant).

### Phase D: advanced directions from newer engines / the article

Only if the user requests maximum performance and accepts more work/quality risk:

- Dedicated kernel auto-search / many kernel variants (the referenced article's 931 iterations) — requires kernel benchmark/compile infrastructure; not the same as option sweeps.
- 4-bit KV cache compression with rotation/outlier handling/codebook, or newer KV formats — current engine may only advertise f16/q8_0; check capabilities. Do not confuse dense weight requantization with KV compression.
- Multi-position verification (`N` draft verification slots), CUDA Graph reuse, filling idle waits — only if engine exposes these; otherwise this is a kernel/scheduler project.
- Chunked KV prefetch/session recovery (e.g. 4KB two-stage prefetch) — distinct from existing KVMem prefix reuse and from PLE mmap warming.
- Lossy speculative acceptance (accepting small-deviation tokens) — changes output semantics; needs explicit consent and quality tests. In this project MTP remained normal standard verification.
Document these as further work; do not imply they were used if they were not.

## 5. Validate and finalize

Before declaring an improvement:

1. Re-run final config at both short and target context from a clean worker start, after stopping all other GPU consumers.
2. Run adjacent paired baseline vs final at target context; record range and acceptance rate. If possible repeat once (at least spot-check).
3. Verify `/health` (`max_context`), `/props` (model, context, KV/MTP settings), and a small chat/tool request.
4. Check the actual launched worker path and args/env in logs. A launcher/console may silently replace your custom worker (`--prefer-bundled-worker`) or drop overlay env; verify with the process command line and engine startup log.
5. Save final config + overlay; keep baseline config backups; keep original and reference workers in clearly named directories. Delete abandoned experimental worker/build directories only after final candidate is validated.
6. Update docs with actual facts: original vs final numbers, exact prompt token counts/output length, env/worker paths, what was lossy, what failed, how to start/rollback, provider sources/commits.

### Honest stopping rule

If after at least 3 goal rounds the same hard limit persists (e.g. prefill is 98.7% pure GPU forward, clock at boost ceiling, 4GB VRAM/PCIe saturated), mark the goal blocked with the quantified bottleneck and the tested alternatives. Then ask the user to choose:

1. accept the best current config and relax the numeric target;
2. allow more aggressive lossy approximations (expert skipping, lower-bit dense/KV, approximate prefill);
3. allow stronger hardware (>=8GB VRAM/higher PCIe) or a deeper kernel rewrite.

Never lower context below the user's floor or change the model to manufacture a passing number.

## 6. Expected deliverables

Leave the workspace with:

- final `launch config` and environment overlay;
- baseline backups and retained original/reference worker directories;
- custom worker (if built) with a small `BUILD.json` recording source/version/arch/SHA256;
- source snapshot/patch/build script if a custom engine was built;
- raw benchmark logs/JSON and benchmark harness;
- one detailed technical report plus one short quickstart (avoid an explosion of overlapping docs);
- a clear one-paragraph summary of what changed, measured gains/ranges, quality caveats, start/rollback commands.

## 7. Failure catalogue (avoid repeating)

- Don't treat higher `Prefill` as always faster; 4GB VRAM can OOM at 2048 and regress even when it starts.
- Don't trust `route-top`/tail-skip/prefill pruning until tested at the target context; quality and acceptance can collapse.
- Don't judge decode by tok/s alone; acceptance-rate changes can mask slower rounds.
- Don't compare best single runs across different prompts/thermal states; report ranges and paired A/B.
- Don't expect KVMem paging knobs to fix a pure GPU-forward bottleneck (here KVMem hooks were only ~1.3% of prefill).
- Don't ship an upstream engine's fast 16K mode for a 128K user.
- Don't blindly enable low-level stage-ring/next, PREFILL_FAST, GDN_PROMPT, STAGED_TILES, cache-bias, expert-swaps, TRIM_STACK, fast-math; these all regressed or were noisy in this project.
- Don't forget that custom worker launch may require inheriting env and avoiding the console's bundled-worker preference.
- Don't claim tool-call smoke tests prove broad quality; they only prove basic behavior/format.
