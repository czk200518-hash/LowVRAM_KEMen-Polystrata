# Qwen4-35B-A3B IQ4_XS 本地推理调优技术报告

版本：2026-12-16  
范围：同一次连续调优工作的完整过程（从 IQ4_XS 起点到最终交付）  
交付状态：用户已接受当前最佳配置；服务与配置已固化。报告编写时服务/控制台已停止，按第 9 节启动。

## 1. 执行摘要

在 RTX 3050 Laptop（4 GiB VRAM）、i5-12500H、31.6 GiB RAM 上，对 **Qwen4-35B-A3B-UD-IQ4_XS**（两个 GGUF 分片，未修改磁盘模型）、单并发 `Concurrency=1`，完成从 KVMem poly13 基线到 KVMem+PolyStrata poly15 合并引擎的调优。最终保留 **131,072 上下文**，真实 **127,642-token 冷提示 + 512 输出**实测通过。

按用户要求，对比从 **IQ4_XS 调优起点**开始（原 Q8 阶段不纳入对比）：

| 版本 | 预填充 tok/s | 输出 tok/s |
|---|---:|---:|
| 最初：IQ4_XS + MTP2 | 约 245 | 16.7–26.2 |
| 最终：交付版 7K | **624.9** | **72.5** |

最终结果：

- **7K，512 输出**：417.6 / 50.3 → **624.9 / 72.5 tok/s**（约 **+49.6% / +44.1%**）。
- **128K 最佳单次**：563.1 / 51.5 → **705.7 / 69.6 tok/s**（约 **+25.3% / +35.1%**）。
- **128K 最终版最近实测**：**677.4 / 69.3 tok/s**（约 +20.3% / +34.6%）。
- **128K 无重复双 +30%**：同配置复测在 600.7–705.7 tok/s 间波动，整机连续压测漂移约 10–15%；一次同接受率背靠背 A/B 为原版 559.8/54.9、调优版 694.3/60.6（约 +24.0% / +10.4%）。

最终生效方案的关键组合是：KVMem 与 poly15 合并 worker、eager KV、`--dense-requant q4_k+head`、Prefill=1856、`--threads 12 --cpu-share 0.7`，以及从 poly16-rc.1 移植的 PLE 预热器。

## 2. 环境与测量口径

### 2.1 软硬件

- GPU：NVIDIA GeForce RTX 3050 Laptop GPU，4 GiB VRAM，sm86，PCIe 4.0 x8（实测 H2D 约 12.6 GB/s）
- CPU：12th Gen Intel Core i5-12500H，12 物理核 / 16 逻辑线程
- RAM：31.6 GiB（Windows 可用物理内存）
- CUDA：13.0.2 / nvcc 13.0.88，CUDART/cuBLASLt 13 DLL
- 编译器：VS 2022 Build Tools MSVC 14.44；CMake + Ninja；Release，`CMAKE_CUDA_ARCHITECTURES=86-real`
- 模型：`Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf` + `00002-of-00002.gguf`（启动参数指向第一分片，引擎自动读第二分片）
- 后端：KVMem/PolyStrata 本地单请求服务，上下文 131,072，KV 格式 q8_0，block 32，MTP window 3（draft 2），DraftScreen on

### 2.2 基准方法

本轮使用 `bench_speed30.py` 在独立端口 18221 启动隔离 worker，避免正式服务占用显存。

- 提示：`long-prompt-128k-guide.txt`，`prompt_tokens=127642`；7K 使用 `scripts/launcher/config.py` 加长指南指令，`prompt_tokens=7146`。
- 输出：`max_tokens=512`、`temperature=0`、`top_p=1`、`seed=0`、`reasoning_effort=none`。
- 预填充速度优先采用引擎原生 `prompt ... read in ... ms (tok/s)`；输出速度采用原生 `generated in ... ms (tok/s)`；统计中同时记录 draft `accepted/offered`。
- 对照：同一轮次/相邻状态下原版与候选运行；关键候选做重复测试。部分结果来自 `/api/monitor/snapshot`，其中 `prefill_compute_ms` 为纯引擎前向，`kvmem_ms` 为 restore/paging/checkpoint/recall 等钩子耗时，`expert_hit_rate` 为解码期间专家命中率。
- 原始 JSON/native/wrapper 日志保存在 `dev/benchmarks/speed30/`（326 文件，约 1.5 MB）；更早实验见 `dev/benchmarks/archive/`。

### 2.3 可比性与统计噪声

1. **不同阶段提示不一致**：前期7K旧引擎结果约 447.5/58.9；前期128K为 127,616-token/24 输出，572.3/53.1。后期从 127,642-token guide/512 输出出发，同提示基线为 563.1/51.5。跨阶段数字看趋势，百分比以同阶段同提示基线为准。
2. **draft 接受率影响输出速度**：输出 tok/s 会随实际答案内容/接受率变化，同一配置不同答案可差 ±20%；CPU 分工调优因此以 `first_to_last_s / (512 - accepted_draft)` 的**每轮耗时**判断。
3. **整机状态漂移**：连续数小时压测后同配置输出可下降约 10–15%；期间 GPU 温度约 44–87°C、功耗约 52–96W、时钟约 2055–2115 MHz，未观察到主导热降频，但 SM 时钟/功耗/系统调度仍有波动。
4. **单次峰值不是保证**：报告同时给最佳单次与最近实测/范围；最终配置选择倾向稳定收益，不把一次异常高或低值当作配置固有属性。

## 3. 前期阶段：IQ4_XS 起点与 KVMem poly13 调优

> 按用户要求不对比 Q8 阶段；本节从已选定的 IQ4_XS 调优起点开始。

### 3.1 起点：IQ4_XS + MTP2（约 7,175 token）

- 已有模型：IQ4_XS 约 29.84 GiB，可基本驻留 31.6 GiB RAM。
- 先做 MTP 调整：草稿数 **3→2**（窗口 4→3），`DraftScreen=true` 保留；4 GiB 下 3 草稿的验证窗口更大，反而变慢。
- 结果：预填充约 **245 tok/s**，首 token 约 **31.3s**，长输出 **16.7–26.2 tok/s**，专家缓存命中约 **14.5–15.5%**。
- 这一步确立了后续所有实验的基线：IQ4_XS、MTP2、单并发。

### 3.2 KVMem poly13 配置/内核开关调优

这一阶段进一步在 `workers/polystrata`（KVMem 定制 poly13）上采用：

- `Prefill=1024`、`DraftTokens=2`、`DraftScreen=true`、`Context=131072`
- `Budget=2048`、`Reserve=2048`、`HostMiB=2048`、`DiskMiB=4096`
- WorkerArgs：`--elastic-experts-headroom --elastic-headroom-mib auto --elastic-physical-reserve-mib 256`

本地 overlay 环境变量：

| 环境变量 | 值 | 目的 |
|---|---|---|
| `STRATA_ROUTE_TAIL_SKIP` | 2 | 跳过 VRAM 外、低权重外围专家；旧引擎生成速度的关键，但有损 |
| `STRATA_DENSE_I8_TC` / `_MIN_T` | 1 / 1 | dense int8 Tensor Core |
| `STRATA_POLY_MOE_FUSED` | 1 | 融合 MoE 路径 |
| `STRATA_POLY_MULTI_SEG_ATTN` | 1 | Qwen4 多段 attention |
| `STRATA_POLY_QSA_UNION` | 1 | QSA union |
| `STRATA_POLY_STREAM_STAGE` | 1 | staging 使用流式 CPU store |
| `STRATA_QWEN4_PLE_AHEAD` | 1 | PLE 预取 |
| `STRATA_POLY_ASYNC_SWAP` / `ASYNC_RETURN` | 1 / 1 | 异步专家交换/返回 |

同时修过本地 overlay 合并逻辑：必须是 **合并 `env` 字典**，而不是让 overlay 覆盖掉底座已有的 `STRATA_FATTN`、`STRATA_FDEC`、`CUDA_DEVICE_ORDER`。

实测（约7,145 token 提示，512输出）：

- 引擎口径预填充 **447.5 tok/s**，纯计算 **452.3 tok/s**；TTFT **15.93s**。
- 长输出 **58.9 tok/s**；工具调用 **71.2 tok/s**，能返回合法 `tool_calls`。
- 专家命中 **47.2%**。
- 多轮复用：第二个请求复用 7,117/7,130 个提示 token，预填充仅 **298 ms**（等效约 2.39 万 tok/s）。

### 3.3 旧引擎为什么停在约 450 tok/s

- 预填充时 GPU 利用率约 **95%**、SM 时钟 **2122–2145 MHz**（高于 2100 MHz 标称 boost）、温度 73–75°C，显存带宽接近上限。
- `Prefill=2048` 直接报 `no VRAM for a prompt's buffers (1084 MiB more)`，即使零专家缓存也放不下；`Prefill=1536` 能启动但更慢。
- 以下路线均未改善（多数为变慢/失败/被拒绝）：

| 类别 | 尝试 | 结果 |
|---|---|---|
| 路由近似 | `route-top 4/6` | 预填充没变快；专家缓存跌至 0–12%，生成大幅下降 |
| 专家权重 | `--skip-weight 0.1` | 请求卡在预填充，已停止 |
| 冷专家机制 | `--cold-lut` / `--cold-q2-lut` | 约106/139 tok/s，预填充暴跌、内存风险高 |
| 草稿 | DMTP drafter（7 草稿） | 预填充约119 tok/s、生成16.2、命中0% |
| 预填充内核 | `STRATA_POLY_PREFILL_FAST=1`、`PROMPT_BLAS=1` | 更慢 |
| 流水线/图 | `STRATA_POLY_STAGE_RING/NEXT=1`、`FULL_GRAPH=1` | 更慢或卡住 |
| 其他 | MTP3、auto-profile、IQ_STAGE_GRID、WIDE_MMA、expert-swaps 256、defer-rank 4、tail-skip 1/4、vram-pool、lookup | 均未超过当前；部分被 KVMem 明确拒绝或严重变慢 |

结论：旧二进制的调参空间到顶，下一步必须升级/修改引擎，或进一步降低量化/换更强 GPU。

### 3.4 upstream poly15 的 16K 快速模式尝试

用户允许修改/更换引擎（但固定同一模型 IQ4_XS）后，这一阶段测试上游 **PolyStrata v0.2.20-poly.15**：

- 同 7K 提示：预填充 416–419→**607–614 tok/s（+46–48%）**；TTFT 18.29→**11.69–11.83s**；端到端 27.17→**19.69–20.72s**（快24–28%）；生成约 **56.8–65.2 tok/s**（相对旧 57.7 持平到 +13%）。
- 14,208-token 提示：TTFT 21.77s、预填充 **654 tok/s**；prompt cache 重复请求 TTFT 约0.41s。
- 但该 4 GiB 卡上必须把 KV 全放 VRAM 才快，**上下文从131,072降到16,384**，KVMem host-tier/召回/监控不可用；工具调用冒烟成功（合法 `tool_calls`）。
- 加 `--kv-resident 8192` 虽能挂 131,072 设置，但 99,264-token 提示仅 **553.6/49.2**，旧 KVMem 同样提示 **553.1/50.5**，长上下文无收益。
- 用户明确 128K（底线 96K）后回退：默认恢复 KVMem poly13 131K，保留 upstream poly15 仅作参考。该阶段末次 127,616-token 旧 KVMem：TTFT 224.24s、预填充 **572.3 tok/s**、输出 **53.1 tok/s**、host 1.84/2.0GB、disk=0、无 OOM。99,264-token prompt 旧 KVMem 预填充553.1、输出50.5。

## 4. 后期阶段：基线、合并引擎与显存换速度

### 4.1 阶段起点

- 默认 KVMem poly13 131K，Prefill=1024，MTP2，overlay 9 项环境变量；upstream poly15 16K 仅 optional/disabled。
- 同提示干净重测：128K guide **563.1/51.5**，7K **417.6/50.3**。此即后期所有同提示百分比的主基线。

### 4.2 KVMem master 试验：为何不直接追新

- 先构建 KVMem master `8ef7705` + 18 patches 的 worker；默认惰性 VMM KV 预留约 115 MiB，只剩约56个专家；设置 `STRATA_KVMEM_LAZY_KV=0` 后约91个专家，7K 可达约421/57.4。
- 但 128K 输出仅约 **37 tok/s**（低于原版 51.5），说明新 KVMem master 的 18 patches 与当前长上下文/4GB 并不匹配，单追它不可行。

### 4.3 KVMem + poly15 合并

思路：保留 KVMem 的 managed KV/host-tier/长上下文能力，同时使用 poly15 的 Qwen4 新内核与选项。

- 在独立 worktree 中以 KVMem 补丁集合并到 poly15 源树：85 个受影响文件、12 个冲突文件；其中冲突块较多的是 `qwen4.cpp` 17 个、`engine.cpp` 27 个，均人工逐项合并。
- 保留 KVMem 的 memory capture / managed KV / paged attention / host tier / elastic hooks 与 poly15 的 QSA、GDN、kernel、draft 选项。
- 旧 KVMem 单请求 `main.cpp` 上补：`--dense-requant`、`--prefill-skip-weight`、`--prefill-cache-bias*`、`--cache-bias-from-rank`、`--consensus-bias` 解析、`Engine::PrefillScope`、decode-begin 钩子等。
- 修编译问题：`tensor_in` 中 `block_` 是 `const Shards*` 不能 `.get()`；`can_fuse_draft` 合并时重复定义；移除重复旧定义。
- 构建：CUDA13.0.88、MSVC14.44、Release、`-DSTRATA_ENABLE_CUDA=ON`、`-DSTRATA_BUILD_TESTS=OFF`、`-DSTRATA_KVMEM_SOURCE_DIR=<kvmem>`、`-DCMAKE_CUDA_ARCHITECTURES=86-real`，Ninja 并行8；产出 sm86-only `strata-poly.exe`（约63.8MB）。
- ABI 经验：在 Engine 中加入 virtual/字段后只重编 main 会导致 `0xC0000005` 启动崩溃；必须 bump `kPolyEngineAbiRev` 并强制删除/重编 `strata-poly` C++ 对象（本报告最终 rev27），否则旧对象与新 vtable/Option 布局混用。

首版合并 + eager KV 的结果：128K **587.9/52.7**，7K **561.3/49.2**。说明仅仅“新内核+旧 KV”不会自动突破，新的瓶颈是 4GB 显存里的专家缓存和 prompt scratch。

### 4.4 核心杠杆：dense `q4_k+head` 加载期重编码

在 worker 参数中加 `--dense-requant q4_k+head`：

- 397 个 dense 张量 + 输出头在**加载时**从原格式重编码为 q4_k；磁盘 GGUF 不变。
- 仅此一项释放 **655.7 MiB VRAM**，常驻专家数从约91提升到 **452（Prefill1856）–502（Prefill1024）**。
- 加载时间从约2s增加到约 **45–50s**（一次性成本），属有损重编码，改变输出分布。

格式对比（7K/相应批次，细节见原始日志）：

| 重编码 | 专家数 | 代表结果 | 结论 |
|---|---:|---|---|
| `q4_k+head` | 452–502 | 7K PB1024 555.0/65.2；PB1536 616.6/74.5 | 选为最终，综合最好 |
| `q5_k+head` | 332 | 7K 497.8/59.2 | 专家少、输出较低，不采用 |
| `q4_0+head` | 498 | 7K 565.3/57.6 | 预填充略高但输出明显低，不采用 |
| `iq4_nl+head` | 469 | 7K 559.6/68.0，加载126s且请求提前结束 | 加载慢、结果不稳定，不采用 |

### 4.5 Prefill batch 扫描与 staging

dense requant 后重新有显存余量，可把 prompt batch 调大以摊薄每层专家 staging 成本。128K（对应阶段、常规自动解码线程）：

| Prefill | 预填充 / 输出 tok/s | 说明 |
|---:|---:|---|
| 1024 | 579.7 / 70.8 | requant 后起点 |
| 1536 | 675.1 / 68.1 | 明显收益 |
| 1664 | 693.5 / 69.1 | 继续提升 |
| 1792 | 705.1 / 59.2 | 预填充峰值区；该次 draft 接受率偏低 |
| **1856** | **705.7 / 69.6** | 最佳单次，最终采用 |
| 1920 | 687.0 / 68.5 | 开始回落 |
| 2048 | 597.3 / 60.9（一次） | 变慢，对 VRAM/probe 状态敏感 |

最优不是最大：2048 明显回退；1856 在“摊薄 staging”与“保留专家/内核效率/VRAM余量”之间最平衡。运行探测也会波动，如 PB2048 曾出现 H2D probe 3.3 GB/s→expert swaps 8（正常约12.5→16），这类系统噪声必须通过重复测试/配对 A/B 识别。

### 4.6 解码侧 CPU 分工

128K monitor 显示解码 `expert_hit_rate≈0.55`，即约45%专家查找不在VRAM，poly15 会把部分专家计算分给 CPU。默认 7 线程/自动 share 没充分利用12物理核：

| 配置（7K PB1536） | 每轮耗时 | 观察 |
|---|---:|---|
| 默认 threads7，自动 share | ~35.4 ms | 基线 |
| threads12，自动 share | ~31.7 ms | 每轮快约10% |
| threads12 + cpu-share 0.5 | ~31.4 ms | 改善 |
| threads12 + cpu-share 0.6 | ~31.3 ms | 改善 |
| **threads12 + cpu-share 0.7** | **~31.0 ms** | 最终，最佳平衡 |
| threads12 + cpu-share 0.8 | ~31.0 ms | 每轮相近但接受率更差 |
| threads16 | ~33.9 ms | 过订阅反而变差 |

7K threads12+0.7 实测 **614.3/72.36 tok/s**（drafts 284/394）；128K 加入 warmer 后最近实测 677.4/69.3。`cpu-share` 主要影响解码/非ahead路径；prefill 仍走 GPU ahead。注意输出 tok/s 受接受率放大/缩小，必须看每轮耗时而不是只看 tok/s。

### 4.7 移植 poly.16-rc.1 的 PLE 预热器

比较 poly15 与 poly16-rc.1 源码差异：22 个文件变化，主要集中当前未启用的 BasinKV 与 PLE warmer；与当前配置直接相关的可移植点是 PLE 预热/页生命周期。

- 移植 `ple_warmer.hpp`、`ple_warmer_os.hpp`、新版 `cold_budget.hpp` 的 PLE 预热判定，以及 Qwen4 `start_ple_warmer/stop_ple_warmer/drop_ple_pages/shrink_arch_host_ram` 和 Engine `conversation_cache_ram_bytes`/`shrink_arch_host_ram` 钩子。
- 在 Windows 上预热 PLE 页后把 active working set 释放到 standby，避免占用过多活跃内存；预热预算同时考虑 pending cold experts 与 conversation cache。
- ABI 26→27，全量重建 `strata-poly` C++ 目标（约90+秒到数分钟），最终 worker 即此构建。
- 7K 实测 **624.9/72.5**（drafts 301/385）；128K 最近 **677.4/69.3**（drafts 300/364），相对此前同配置热态594.2/61.5恢复明显。因整机波动较大，预热器单独贡献不宜夸大，但无回退故保留。

### 4.8 仅解码 PLE direct 实验（默认关闭）

完整 `--ple-direct`（mmap→直接行读取）7K 结果：预填充 **443.8**（大幅变慢）、输出 **75.4**（每轮约29.5ms）；因预填充代价太大不采用。为进一步验证输出收益，加入实验开关 `STRATA_PLE_DIRECT_DECODE=1`：

- 在 decode-begin 时停止 mmap warmer、用 `PleReader` 打开缓存的直接读取器、分配缺失的 `h_ple_raw_` pinned 行缓冲、将 `ple_table_` 置空并释放 mmap 页。
- 调试过程：最初崩溃于 `h_ple_raw_` 为空（mmap 模式 alloc 时未分配），后补齐；最终成功运行但配对每轮约 **34.6ms**，mmap 对照约 **34.7ms**，没有稳定收益。
- 该实验钩子保留在合并源码中但**默认未启用**；生产配置仍为 mmap PLE + 预热器。

## 5. 失败实验汇总与原因归类

### 5.1 前期阶段（IQ4_XS 起点之后）

见 3.3 表。核心结论：旧 KVMem poly13 二进制里可用开关有限，很多上游新预填充特性（如 `STRATA_MTP_ROOM_MIN`、`--prefill-head-alias`、`STRATA_PREFILL_CPU_SHARE` 等）并不存在于该二进制；旧引擎只能通过换/改引擎才有突破。

### 5.2 后期阶段

| 类别 | 具体尝试 | 结果/原因 |
|---|---|---|
| 调度/流水线 | stage-ring 1；stage-ahead > prompt + CPU share；no-ahead；PREFILL_FAST；GDN_PROMPT；STAGED_TILES | 预填充显著变慢：stage-ring约361–405；CPU share约286–468；no-ahead约380；PREFILL_FAST约420/64；GDN_PROMPT约534/59；STAGED_TILES约523/64 |
| 路由近似 | route-top 6；prefill-skip-weight 0.10/0.11/0.12；prefill-cache-bias；decode cache-bias；tail-skip3 | route-top变慢且质量降；skip在128K变慢(612.8/43.4)；bias接受率下降；tail3无明确收益 |
| 显存/交换 | expert-swaps 8/16/32；TRIM_STACK=0；stage-mib；block64 | 无稳定收益或变慢；block64出现重复/接受率异常，弃用 |
| 编译 | `--use_fast_math` + `/O3` | 加载216s、7K 440.8/35.8，全面变慢，弃用 |
| 格式 | q5_k/q4_0/iq4_nl dense requant | 见4.4，均不如q4_k+head |
| PLE | `--ple-direct`；仅解码 direct | 见4.8，不启用 |
| 其他 | QSA_V3=1；STREAM_STAGE=0；MTP draft3/4 | QSA_V3约593/68、STREAM_STAGE=0约596/67、MTP3约63.9（低于MTP2），均无优势 |

### 5.3 噪声/反直觉记录

- `PB2048` 曾因 H2D 探测 3.3 GB/s→swaps8 明显慢；正常约12.5 GB/s→swaps16。探测是启动时噪声来源，必要时强制指定 expert-swaps 或重复测试。
- 同一最终配置 128K 曾 705.7/69.6、600.7/59.9、694.3/60.6、677.4/69.3；整机状态/接受率影响超过很多单项开关。
- 某些失败实验（如 skip/prefill bias）在7K看似小涨，到128K反而跌；**一切以目标长上下文为准**。
- `--ple-direct` 解码快但预填充慢；拆开验证后发现每轮无收益，证明不能只看表面 tok/s。

## 6. 最终结果与证据

### 6.1 从 IQ4_XS 起点到最终（7K 短上下文）

| 阶段 | 预填充 tok/s | 输出 tok/s |
|---|---:|---:|
| IQ4_XS + MTP2（起点） | 约245 | 16.7–26.2 |
| KVMem poly13 调优后 | 447.5（引擎）/452.3（纯计算） | 58.9（工具71.2） |
| upstream poly15 16K 快速模式（违反128K约束，已回退） | 607–614 | 56.8–65.2 |
| **最终版 7K** | **624.9** | **72.5** |

### 6.2 128K 主对比

| 阶段 | 预填充 tok/s | 输出 tok/s | Drafts | 说明 |
|---|---:|---:|---|---|
| 同提示主基线：KVMem poly13 | 563.1 | 51.5 | 263/401 | 主基线 |
| 合并 poly15 + eager，无requant | 587.9 | 52.7 | 251/396 | 初版，收益有限 |
| + q4_k+head，Prefill1024 | 579.7 | 70.8 | 299/377 | 输出先改善 |
| + q4_k+head，Prefill1536 | 675.1 | 68.1 | 277/373 | 批量收益 |
| + q4_k+head，Prefill1664 | 693.5 | 69.1 | 286/389 | |
| + q4_k+head，Prefill1792 | 705.1 | 59.2 | 254/399 | 低接受率 |
| + q4_k+head，Prefill1856 | **705.7** | **69.6** | 289/377 | 最佳单次 |
| 同配置复测 | 600.7 | 59.9 | 288/376 | 漂移 |
| 调优版背靠背 A/B | 694.3 | 60.6 | 281/379 | 原版对照559.8/54.9 |
| **最终：PLE warmer + threads12 + share0.7** | **677.4** | **69.3** | 300/364 | 最近一次 |

相对同提示主基线（563.1/51.5）：最佳 128K 约 **+25.3%/+35.1%**，最近约 **+20.3%/+34.6%**；7K 相对417.6/50.3约 **+49.6%/+44.1%**。未从 IQ4_XS 起点直接计算百分比：前后阶段提示不完全相同，仅列原始数字。

## 7. 瓶颈量化与停止原因

以一次 live 128K 请求的 `/api/monitor/snapshot` 为例：

- `prefill_ms = 184846.6`
- `prefill_compute_ms = 182344.6`（**98.7%**）
- `kvmem_ms = 2472.2`（约1.3%；paging 870.5、checkpoint 521.7 等）
- `prompt_new_tokens=128154`（含 query replay 512），`prefill_compute_tps≈702.8`（纯计算）
- 同次 decode 受 draft 接受率影响：`decode_tps≈56.6`、drafts 263/397，`expert_hit_rate≈0.55`

因此 128K 预填充的主要成本是 GPU Qwen4 前向与专家 staging，不是 KVMem 钩子。硬件限制为 4 GiB VRAM、H2D 约12.6 GB/s、长跑 SM 约2.05–2.12 GHz（上限2.1 GHz）。已达到 4 GiB 卡上继续靠配置调参的边际上限；要稳定达到双项 +30% 需更内核级改写、更激进有损近似（降低专家/模型精度）或 ≥8GB VRAM / 更高 PCIe 硬件。经3个目标轮次后无法再取得可重复的所需提升，目标标记 blocked；用户随后明确接受当前最佳配置作为完成。

## 8. 质量、风险与适用边界

1. **有损近似**
   - 起点已是用户接受的 IQ4_XS 模型；本次没有更换模型。
- `STRATA_ROUTE_TAIL_SKIP=2` 会跳过 VRAM 外低权重专家，前期阶段已将其作为旧引擎生成速度关键；可能改变回答。
   - `--dense-requant q4_k+head` 对397个密集张量和输出头加载期重编码，会改变输出分布；未做广域质量/长文推理评测，只验证速度、服务健康与工具调用/基础正确性。
2. **启动成本**：dense requant 使每次 worker 启动/加载多约45–50s；模型只加载一次后服务常驻。
3. **并发/上下文边界**：只验证单并发；`Concurrency>1`/batch MTP 方向早先测试无收益并已弃用；上下文上限131072，未声称支持更长上下文。
4. **回退**：保留原版 `workers/polystrata/` 与基线配置；回退步骤见第9.3节。
5. **实验钩子**：源码保留默认关闭的 `STRATA_PLE_DIRECT_DECODE`；生产配置未开启，不要误以为生效。

## 9. 运行与复现

### 9.1 当前配置

- Worker：`kvmem-v0.20.poly2/workers/polystrata-poly15kvmem/strata-poly.exe`
- `launch-draft.json`：Context=131072、Prefill=1856、DraftTokens=2、DraftPolicy=adaptive、DraftScreen=true、BlockTokens=32、KvType=q8_0、Concurrency=1、VramReserveMiB=256、RetainedSessions=2、elastic WorkerArgs。
- overlay env：`STRATA_KVMEM_LAZY_KV=0`；`KVMEM_POLY_EXTRA_ARGS=--dense-requant q4_k+head --threads 12 --cpu-share 0.7`；前期已有10项内核/路由env保留。

### 9.2 启动

报告编写时服务/控制台已按要求关闭。重启（在 `kvmem-v0.20.poly2` 目录）：

```powershell
cd kvmem-v0.20.poly2
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\windows\start-tuned-console.ps1
```

在控制台点“启动服务”或 POST `/api/launcher/start`；约50秒后检查：

```powershell
Invoke-WebRequest http://127.0.0.1:18200/health
Invoke-WebRequest http://127.0.0.1:18199/api/launcher/status
```

不要用默认 `start-ui.ps1`：它带 `--prefer-bundled-worker`，会强制换回原版 worker。预期日志：`dense requant (q4_k+head): 397 tensors ... saved 655.7 MiB`、`452 ... routed experts in VRAM`、`12 CPU threads`。

### 9.3 回滚

把 `build/local-console/launch-draft.json.baseline-20261216` 和 `run-config-overlay.json.baseline-20261216` 覆盖回同名的当前文件，然后按9.2重启。原版 worker 在 `workers/polystrata/`。

### 9.4 源码与重建

- `dev/src/polystrata-kvmem-merged/`：最终合并源码快照（KVMem master `8ef7705`+18 patches 合入 poly15 `d729601`，并移植 poly16rc1 `7182200` PLE warmer/cold-budget/Engine hooks；含默认关闭 decode-direct 实验）
- `dev/src/kvmem/`：KVMem 依赖源码；`dev/patches/`：`kvmem-poly13-full.patch`、`poly13-to-15.patch`
- `dev/benchmarks/speed30/`：最终基准原始JSON/native/wrapper日志；`dev/benchmarks/prompts/`：128K/96K/7K提示；`dev/benchmarks/archive/`：历史轮次
- 重建：`powershell -NoProfile -ExecutionPolicy Bypass -File .\dev\scripts\build-worker.ps1` → `dev/build/poly15/strata-poly.exe`（VS2022 Build Tools + CUDA13；标准Release；当前未保留构建缓存，重建约10分钟）
- Reference engines：`workers/polystrata/` 原版基线/回滚；`workers/polystrata-poly15/` 上游 poly15；`workers/polystrata-poly16rc1/` 上游 poly16rc1；最终 worker `BUILD.json` 记录来源与 SHA256 `2E030A8D...A6B6C257`（完整值见文件）。已删除淘汰的 master/fast worker、fast-math构建、安装器、旧worktree与旧备份。
