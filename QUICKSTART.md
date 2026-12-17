# 快速开始

## 把这套 Skill 交给 AI

把 [SKILL.md](SKILL.md)（英文）或 [SKILL.zh-CN.md](SKILL.zh-CN.md)（中文）交给具备终端、文件读写、代码修改和长时间实验能力的 AI，并附上：

```text
请完整阅读并遵循这份 Skill。先盘点本机硬件、模型、推理引擎、上下文/并发约束和现有配置，
不要直接改配置；按 Skill 的测量协议先建立可重复基线，再分阶段调优并给出实测对比。
```

提醒执行 AI：**同一条技术路线，参数自己推导，不要照抄 Skill 中的示例数值。**

## DSH 本地安装（可选）

创建目录并放入 `SKILL.md`：

```powershell
New-Item -ItemType Directory -Force "$HOME\.dsh\skills\low-vram-llm-inference-tuning" | Out-Null
Copy-Item .\SKILL.md "$HOME\.dsh\skills\low-vram-llm-inference-tuning\SKILL.md"
```

之后直接提到 `low-vram-llm-inference-tuning`。

## 一键上传

双击 [一键上传到GitHub.bat](一键上传到GitHub.bat)，按提示输入 GitHub 空仓库 HTTPS 地址；或参见 [README.md](README.md) 的命令行方式。

详细案例与边界见 [TECHNICAL_REPORT.md](TECHNICAL_REPORT.md)。
