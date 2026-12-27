<p align="center"><img src="app/Resources/icon.png" width="128" alt="Cielibredive"></p>

<h1 align="center">Cielibredive</h1>

<p align="center">用说话或打字操作 Mac 的小助手<br><sub>A small voice-driven computer-use agent for macOS, in Swift and Python</sub></p>

<p align="center">
  <a href="#能做什么">能做什么</a> ·
  <a href="#安装">安装</a> ·
  <a href="#架构">架构</a> ·
  <a href="#安全">安全</a> ·
  <a href="#隐私">隐私</a> ·
  <a href="#实测">实测</a>
</p>

说一句“把标题改成季度总结”，它会看屏幕、决定下一步、动手，再看一眼结果，直到做完。看论文时问“这张图什么意思”，它会把简短的讲解写在图旁边。

平时它只是程序坞里的一个图标。点一下，“Cie”三个字母飞出来，展开成屏幕上方的小浮条；再点一下就飞回去。

需要 macOS 26 或更高版本。项目仍在开发中，目标是在 Mac 的常规任务上接近 OpenAI Skydive 的体验。

## 能做什么

| | 例子 | 怎么完成 |
|---|---|---|
| **打开** | “打开计算器和词典”“打开信息论的文件夹” | 名字对得上时在本机直接打开，不经过模型 |
| **操作** | “往下翻三页”“把标题改成季度总结”“再除以 16” | 点击、输入、快捷键、滚动、拖动，每做一步都重新看屏幕 |
| **讲解** | “这张图什么意思”“这个公式在算什么” | 放大相关区域细读，把 1–8 张小卡片写在旁边 |
| **记住** | “记住我的组会在周三” | 写入本机的长期记忆，以后的任务都会参考 |

中英文可以混着说。周围人的闲聊会被判断为“不是在对它说”而忽略。

## 使用

| 操作 | 方法 |
|---|---|
| 打开或收回浮条 | 点程序坞图标，或按 ⌃⌥空格 |
| 暂停或继续 | ⌃⌥P，或说“暂停”“继续” |
| 立即停止 | Esc，或说“停” |
| 编辑常用词和长期记忆 | 右键浮条 |

浮条打开就开始听，收回就关掉麦克风。3 分钟没人说话也会自动关掉。任务进行中你一点鼠标、滚动或打字，它就暂停让给你。

## 安装

需要 Xcode、Python 3.12 和一个 DeepSeek API 密钥。

**1. 安装 Python 部分**

```bash
python3.12 -m venv .venv
.venv/bin/pip install -e '.[speech]'
```

**2. 准备签名证书**

macOS 按签名证书记住已授予的权限，所以要用一张固定的证书。在“钥匙串访问”的“证书助理”里创建一张自签名的“代码签名”证书，把公钥以 DER 格式（`.cer`）导出到 `.phase0/Cielibredive-Development.cer`。这个文件夹不会进入 Git。

**3. 放好密钥**

在 `~/Library/Application Support/Cielibredive/credentials.env` 写入一行，并把文件权限设为 600，否则应用拒绝读取：

```
CIELIBREDIVE_DEEPSEEK_API_KEY=你的密钥
```

**4. 构建并打开**

```bash
./start_app.sh
```

按提示授予屏幕录制和辅助功能权限，用语音时还需要麦克风。

**可选：更准的双语识别。** 不装也能用，会退回系统听写。

- SenseVoice：从 [sherpa-onnx 的模型发布页](https://github.com/k2-fsa/sherpa-onnx/releases/tag/asr-models)下载 `sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17`，把 `model.int8.onnx` 和 `tokens.txt` 放进 `~/Library/Application Support/Cielibredive/models/sense-voice`。
- Qwen3-ASR：通过 MLX 在本机运行，对比测试中混说最准。位置、版本和校验值见 [BASELINE.md](BASELINE.md)。

## 架构

应用由一个 Swift 主程序和两个 Python 子进程组成。核心原则是：**模型只提出建议，由 Swift 在本地检查后才动手。**

```mermaid
flowchart TB
    You(["你"]) -- "说话" --> Ear
    You -- "打字" --> Agent

    subgraph App["Swift 主程序：能操作桌面，不持有密钥"]
        Ear["Ear<br>收音与断句"] --> Agent["Agent<br>任务循环"]
        Agent <--> Desktop["Desktop<br>看屏幕与执行"]
        Policy["Policy<br>安全规则"] --> Desktop
    end

    subgraph Children["Python 子进程：碰不到桌面"]
        Transcribe["transcribe.py<br>本机识别"]
        Planner["planner.py<br>请求与解析"]
    end

    Ear <-- "管道" --> Transcribe
    Agent <-- "本机 WebSocket" --> Planner
    Planner <-- "HTTPS" --> DeepSeek[("DeepSeek")]
    Desktop <--> Mac["Mac 上的 App"]
```

### 一个任务怎么走完

1. **看**。`Desktop` 截取前台 App，同时通过辅助功能接口读出按钮、输入框等控件，编上号。模型优先用编号指认目标，比猜坐标可靠；列表里没有的才用像素坐标。
2. **想**。`planner.py` 把目标、已做的步骤、控件列表和截图发给模型。模型每次只能回复一个动作，例如 `click 12`、`type "季度总结"`、`press cmd+s`。不符合语法的回复一律拒绝，不猜测、不修补。
3. **查**。`Policy` 判断动作有没有风险，有风险而你没要求过的先问你。动手前再确认窗口、焦点和目标位置没有变，变了就重新看。
4. **做**。`Input` 发送鼠标和键盘事件。已经发出的动作不会盲目重试。
5. **再看**。等画面稳定后，把这一步带来的变化写进步骤，模型据此决定下一步。

一个任务最多 30 步，连续 4 步没有效果就停下来问你。

### 从说话到动手

- **断句**：`Ear` 根据停顿切出一句话，声音只留在内存里。
- **识别**：`transcribe.py` 在本机识别整句。依次选用 Qwen3-ASR、SenseVoice，都没有时用系统听写。两个识别器结果不同时一并交给模型判断。
- **筛选**：听到的话如果开头不像指令，先只把文字发给模型，判断是不是在对它说。判断为是，才会看屏幕。
- **抢跑**：一句话还没说完时可以先准备第一步，说完且内容没变就直接用，但不会提前执行点击或输入。

### 讲解

模型先圈出问题涉及的区域，应用以屏幕的原始分辨率重新截图，并把该区域放大，再让模型带着思考模式细读。答案由 `Notes` 画成卡片，尽量放在圈出的区域之外。第一张是结论，绿色标成立的条件，橙色标限制或错误。

### 目录

| 位置 | 内容 |
|---|---|
| [`Agent.swift`](app/Sources/Cielibredive/Agent.swift) | 任务循环、语音指令、暂停和恢复 |
| [`Desktop.swift`](app/Sources/Cielibredive/Desktop.swift) | 截图、执行动作、打开 App 和文件 |
| [`Accessibility.swift`](app/Sources/Cielibredive/Accessibility.swift) | 读取控件、菜单栏和程序坞图标 |
| [`LiveScreen.swift`](app/Sources/Cielibredive/LiveScreen.swift) | 低频屏幕流，用来在本机察觉画面变化 |
| [`Policy.swift`](app/Sources/Cielibredive/Policy.swift) | 模型无法更改的安全规则 |
| [`Verification.swift`](app/Sources/Cielibredive/Verification.swift) | 只凭本机证据判断是否真的完成 |
| [`Input.swift`](app/Sources/Cielibredive/Input.swift)、[`Hands.swift`](app/Sources/Cielibredive/Hands.swift) | 发送鼠标键盘事件；察觉你在操作并让开 |
| [`Ear.swift`](app/Sources/Cielibredive/Ear.swift)、[`Transcriber.swift`](app/Sources/Cielibredive/Transcriber.swift) | 收音、断句，管理识别进程 |
| [`Planner.swift`](app/Sources/Cielibredive/Planner.swift) | 启动 `planner.py` 并与它通信 |
| [`Memory.swift`](app/Sources/Cielibredive/Memory.swift)、[`Metrics.swift`](app/Sources/Cielibredive/Metrics.swift) | 常用词和长期记忆；只含数字的耗时记录 |
| [`App.swift`](app/Sources/Cielibredive/App.swift)、[`Bar.swift`](app/Sources/Cielibredive/Bar.swift)、[`Mark.swift`](app/Sources/Cielibredive/Mark.swift)、[`Notes.swift`](app/Sources/Cielibredive/Notes.swift) | 启动、浮条、图标与飞行动画、讲解卡片 |
| [`planner.py`](src/cielibredive/planner.py) | 提示词、请求模型、动作语法 |
| [`office.py`](src/cielibredive/office.py)、[`skills/`](src/cielibredive/skills) | Office 命令和各 App 的操作说明，只在该 App 位于最前面时附上 |
| [`transcribe.py`](src/cielibredive/transcribe.py) | 本机语音识别 |

## 安全

- **密钥隔离**：只有 `planner.py` 读得到密钥，它只请求固定的 DeepSeek 地址，不跟随重定向，也不使用代理设置。Swift 与它的连接限于本机，并用一次性口令握手。
- **屏幕内容只是数据**：模型被要求不听从网页、文档或消息里的文字。即使它听从了，本地规则仍然有效。
- **先问再做**：发送、提交、删除、退出、安装等操作，只有你亲口或打字要求过才直接做，否则先问。付款、授权、永久删除等每次都问。
- **语音只能拒绝，不能批准**：批准的话可能来自视频或旁人。
- **从不接触**：密码管理类 App、系统的密码和授权弹窗、密码输入框。
- **停止立即生效**：停止之后不再发出任何动作，迟到的模型回复会被丢弃。已经发出的动作无法撤回。

这些规则靠按钮名称和关键词判断，不能保证万无一失。重要操作请自己看着。

## 隐私

| 数据 | 去向 |
|---|---|
| 声音 | 只在这台 Mac 上识别，不保存、不上传 |
| 听到的文字 | 发给 DeepSeek，用来判断是不是在对它说，以及执行任务 |
| 截图和控件文字 | 执行任务时把前台 App 的发给 DeepSeek，不写入硬盘 |
| 选中的文字、常用词、长期记忆 | 执行任务时随请求发给 DeepSeek |
| 耗时记录 | 只存在本机，只有数字和类别，没有原话、名称和图片 |

## 实测

30 个固定任务，用真实模型在一台 Mac 上各跑一次，有一题因环境原因跳过。涵盖打开、计算、文本编辑、访达、网页和讲解等。

| 项目 | 结果（2026-12-27） |
|---|---|
| 完整一轮 | 29 题中通过 27 题 |
| 每题耗时（可比的 23 题，修正后） | 中位数 4.0 秒，P95 12.9 秒 |
| 听到的话是不是指令（42 句新句子） | 41 句判断正确 |

样本小，只代表这台 Mac 上的这些任务，不是通用准确率。未通过的题、修正过程和复现方法都在 [BASELINE.md](BASELINE.md)。

**已知不足**：每次只看当前屏幕，不会通读整篇 PDF；从图上读出的数值是估计值；完成与否只有部分任务能在本机自动核实，其余会标明“未核实”；没有直接读写文件或运行命令的能力。

## 开发

```bash
swift test --package-path app        # Swift 测试
.venv/bin/python -m pytest tests     # Python 测试，需要 pip install -e '.[dev]'
./start_app.sh --self-test           # 实机自检：只操作自建窗口，不联网
.venv/bin/python -m cielibredive.stats   # 汇总本机的耗时记录
```

## 贡献者

| | 贡献 |
|---|---|
| [**dongmingwang-copilot**](https://github.com/dongmingwang-copilot) | 发起项目，决定方向、交互和取舍，日常使用与实机验收 |
| **Claude**（Anthropic） | 任务循环、语音与讲解、安全规则、浮条和动画、测试与修正 |
| **Codex**（OpenAI） | 接入本机 Qwen3-ASR、Office 操作指引、实时屏幕检查和结果核实 |

## 许可证

[Apache-2.0](LICENSE)
