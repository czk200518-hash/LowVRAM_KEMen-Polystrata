# Low-VRAM Local LLM Inference Tuning Skill

一个面向低显存设备的技术调优 Skill 与真实案例报告：让其他 AI 沿用同一套**诊断思路、实验顺序和判断标准**，但根据目标机器重新测量并推导参数，而不是照抄参考配置。

本仓库只提供方法、技术报告与上传工具，不包含 30GB 模型文件、Windows worker 二进制或私有运行日志。

## 核心思想：同一条路线，参数自己推导

Skill 中的数字和开关都只是参考案例，不是默认答案。执行 AI 应遵循：

```text
建立基线 → 诊断瓶颈 → 扫安全参数 → 释放显存/提高专家驻留
→ 重扫 batch 与解码分工 → 必要时升级/合并引擎
→ 配对 A/B 验证 → 固化配置、回滚与诚实边界
```

具体值（如 Prefill、线程数、`cpu-share`、量化格式、MTP 草稿数）必须由目标机器上的实测结果决定。

## 文件

| 文件 | 说明 |
|---|---|
| `SKILL.md` | 英文 Skill，可直接安装/交给 AI |
| `SKILL.zh-CN.md` | 中文完整版，便于审阅或交给中文模型 |
| `QUICKSTART.md` | 如何使用和安装这份 Skill |
| `TECHNICAL_REPORT.md` | 真实两段会话调优案例的详细技术报告（仅供参考） |
| `upload-github.ps1` | 一键初始化、提交、设置远端并 push |
| `一键上传到GitHub.bat` | 双击入口，调用上面的 PowerShell 脚本 |
| `.gitignore` | 忽略常见临时文件 |

## 快速使用

把 `SKILL.md`（或 `SKILL.zh-CN.md`）作为附件/提示词交给具备终端、文件读写和代码修改能力的 AI：

```text
请完整阅读并遵循这份 Skill。
先盘点本机硬件、模型、推理引擎、上下文/并发约束和现有配置，不要直接改配置；
按 Skill 的测量协议先建立可重复基线，再分阶段调优并给出实测对比。
```

DSH 本地安装：把 `SKILL.md` 放到

```text
~/.dsh/skills/low-vram-llm-inference-tuning/SKILL.md
```

然后直接提到 `low-vram-llm-inference-tuning` 即可触发。

## 参考案例摘要

案例来自 4 GiB RTX 3050 Laptop + 32 GiB RAM 上的 Qwen4-35B-A3B IQ4_XS（KVMem + PolyStrata）。按前序会话的 IQ4_XS 阶段开始：

| 阶段 | 预填充 / 输出 tok/s |
|---|---:|
| 前序 IQ4_XS + MTP2 起点 | 约 245 / 16.7–26.2 |
| 前序 KVMem poly13 最终（7K） | 447.5 / 58.9 |
| 本次最终 7K | **624.9 / 72.5** |
| 本次接手 128K 基线 | 563.1 / 51.5 |
| 本次最终 128K | 最佳 705.7 / 69.6；最近 677.4 / 69.3 |

**边界**：128K 没有可重复双项 +30%；最终配置只是该机器/模型上的最佳折中，不保证其他硬件或模型得到相同数字。详见 `TECHNICAL_REPORT.md`。
