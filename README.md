# MinuteFlow — macOS 与 Windows

简体中文 | [English](README_EN.md) | [Windows](windows/README.md)

MinuteFlow 是一款原生会议录音与转写工具。macOS 用 SwiftUI/AppKit，Windows 用 WPF/.NET。录音在本机采集；开启转写时，应用把短音频片段交给你配置的 ASR 服务。

> **0.17.0（22）：macOS 多人分段预览源码。** 此分支对应已在维护者 Mac 安装的预览版；公开源码不预填私人接收端。没有新增 GitHub Release。Windows 源码仍随仓库保留，未移植或验证这次的 macOS 功能。见[更新日志](CHANGELOG.md)。

## macOS：录音、分人、校正

1. 线上会议选择系统声＋麦克风双轨；同桌开会可用仅麦克风模式。双轨分别分析原始音源，并生成同步回放。
2. 在「设置 → AI 服务」填写 ASR 的 Base URL、Token 和模型。小米 MiMo Token Plan 可用 `mimo-v2.5-asr`；也可使用兼容 OpenAI 音频转写接口的服务。
3. 结束录音后看逐字稿里的「说话人 1、2、3……」。MinuteFlow **在本机分析录音**，再按时间把分组与逐字稿对齐，不依赖 ASR 返回说话人标签。
4. 可以按说话人筛选、按时间回听、重命名、逐段改归、创建新组、合并组或撤销最近一次标签修改。人工标签随 Markdown 保存，重跑不会悄悄覆盖。音频还在时可重新分析。

每条音轨的算法候选上限是 **8 组**，不是准确识别 8 人的承诺。串音可能让同一个人分成两组；重叠或证据不足的片段可能标为「待确认」。这是**单场分组**，不是录入声纹或跨会议自动认人。合成样例验证过分轨、待确认和人工标签往返；真实 3～5 人会议的准确率仍待验证。

## 保存与隐私

- 在「设置 → 录音」决定新会议是否长期保留音频。如果关闭，必须先开启并配置转写。只有处理达到要求、文字成功保存并可读回后，才清理本场临时音频。未完成时保留音频供重试；也可明确放弃分人，但仍须满足文字保存条件。不会因此清理历史录音。
- 新逐字稿以 Markdown 保存，保留原始识别及可编辑文字。旧 JSON 可读；已有 AI 纪要和 AI 排版稿仍可查看，这个 macOS 版本不生成新的纪要或排版稿。
- 可选的 SSH 同步默认关闭。启用后，只向明确配置的接收端发送原始逐字稿 Markdown，不传音频、JSON、纪要或凭据。见 [Markdown 与接收端设置](docs/markdown-sync.md)。这与 ASR 音频上传是两条独立链路。
- macOS 凭据保存在本机加密文件中，不进入会议目录。默认会议根目录是 `~/Library/Application Support/MinuteFlow/Sessions/`。

## 构建与验证

macOS 14+。用 Xcode 打开 `MinuteFlow.xcodeproj`，选择合适的开发签名与 **My Mac**。首次录音需要麦克风权限；采集系统声时还需要屏幕与系统音频录制权限。发布构建参考 [macOS 签名说明](docs/macos-signing.md)。

使用匹配的 Swift 工具链运行 `swift test`；可运行 `bash scripts/check-markdown-flow.sh` 做不访问真实录音或云端的合成检查。Windows 构建、安装和数据差异见 [Windows 说明](windows/README.md)。本分支不提供新版安装包。

## 版本历史与贡献

[更新日志](CHANGELOG.md)记录各阶段。`legacy-history` 保留已恢复的早期源码；没有可靠源码的 0.9.0、0.10.0 不补造源码记录。[贡献指南](CONTRIBUTING.md) · [安全反馈](SECURITY.md) · [MIT License](LICENSE)
