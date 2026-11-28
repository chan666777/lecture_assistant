# 课堂同传助手 (Lecture Assistant)

面向日本大学中国留学生的跨平台实时日语课堂同传、自动分节总结与 AI 助教应用（支持 **iOS / Android / Windows**）。

> **隐私与安全**：所有 API Key、课程数据库、录音转写和 Markdown 笔记全部保存在用户自己的设备本地，不经过任何第三方中转服务器。

---

## 核心功能

### 1. 多引擎实时日语语音识别（ASR）
| 平台 | 推荐免费离线引擎 | 其他支持 |
| --- | --- | --- |
| **iOS** | **iOS 26+ `SpeechAnalyzer` / `SpeechTranscriber`**（与系统「实时字幕」同源端侧神经网络引擎，无限时长；iOS 15~25 自动回退 `SFSpeechRecognizer`） | 本地 SenseVoice（sherpa-onnx）、Soniox、Deepgram、OpenAI Realtime |
| **Windows** | **Windows 11 自带实时字幕（UI Automation）** / **WASAPI Loopback 电脑系统音频直录**（网课免虚拟声卡） | 本地 SenseVoice（sherpa-onnx）、Soniox、Deepgram、OpenAI Realtime |
| **Android** | **本地离线 SenseVoice int8 + Silero VAD**（应用内一键下载 158 MB 模型，零费用） | Soniox、Deepgram、OpenAI Realtime |

### 2. 上下文纠错批量翻译（最新优先队列）
* 默认每 **10 句**打包翻译一次（可在设置调整 1~20 句），可随时点击 **「立即翻译」** 提前触发。
* 提示词自动注入：**课堂 100 字整体总结 + 当前小节总结 + 课程/文件夹/全局三级术语表 + 前文语境（默认 4 句）**，让大模型先修复 ASR 同音错字再输出自然中文，而非 1:1 机械直译。
* **最新优先队列（Priority Queue）**：积压数百句时，永远先翻译最新句子再逐批回补旧句，听课新句自动插队。
* **自动重试 & 一键重试全部失败句**：超时、断流、429 限流自动指数退避重试（最多 3 次，大批次自动对半拆分），支持一键重试全部失败句或随时暂停队列。

### 3. 自动分小节 + 每 5 分钟课堂实时总结
* 听课期间每 **5 分钟**（可调）或手动点击 **「立即总结」**，自动输出：
  * 100 字课堂整体总结
  * 最新在讲的内容 & 最新在做的事情（作业/例题/板书等）
  * 自动划分小节目录（小标题 + ≤100 字小节总结），点击小节一键跳转对应原文位置
* 同步导出 `课堂笔记.md` 与 `课堂总结.md`。

### 4. 高思考 AI 课堂助教（防爆上下文 + 工具调用）
* 兼容任意 OpenAI 兼容接口（内置 DeepSeek / OpenAI / Gemini / 通义千问一键预设），Windows 端还可选接本机 Codex CLI。
* **默认开启高思考模式**（如 DeepSeek 自动启用 `deepseek-reasoner`，翻译继续用 `deepseek-chat` 互不拖慢），可在助教右上角或设置里随时切换 `高 / 中 / 低 / 关闭思考`，支持折叠查看思考过程与 Markdown 完整渲染。
* **按需工具调用（Function Calling）**：默认只把课堂整体摘要与小节目录放入上下文，Agent 自主调用工具（`get_section_transcript` / `search_transcript` / `get_latest_transcript` / `get_sentence_range`）按需拉取**纯日语原文**。
* **自动压缩上下文**：默认达到 `700k` tokens（可在设置自定义）自动总结压缩历史对话，防止长课对话撑爆上下文。

### 5. 文件夹式课程管理
* 像文件管理器一样用多级文件夹分类学期与课程，支持文件夹共享术语表、课程专属术语表、全文搜索、移动与续听，自动镜像到本地 Markdown 目录。

---

## 安装与使用

### 下载安装包
可前往本仓库的 **Actions**（或 Releases）下载对应平台安装包：
* **Android**：下载 `lecture_assistant-android.apk` 直接安装（支持 Android 7.0+）。
* **iOS**：下载未签名 `lecture_assistant-unsigned.ipa`，使用电脑端 [Sideloadly](https://sideloadly.io/) / AltStore 登录自己的 Apple ID 自签名安装。
* **Windows**：通过 Flutter 本地编译运行（见下方）。

### 本地开发与编译
环境要求：Flutter `3.50+` / Dart `3.14+`。

```bash
flutter pub get
flutter analyze
flutter test

# Windows
flutter run -d windows

# Android APK
flutter build apk --release

# iOS（需要 macOS + Xcode 26 SDK 以启用 iOS 26 SpeechAnalyzer）
flutter build ios --release --no-codesign
```

---

## License

本项目采用 [MIT License](LICENSE) 开源。
