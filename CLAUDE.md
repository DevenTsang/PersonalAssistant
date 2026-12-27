# CLAUDE.md — PersonalAssistant（iOS 语音助手）

## 定位

- 只开发端侧 iOS App（SwiftUI，iOS 26+，自用不上架）；服务端只提需求。
- 连接本机 agent_platform：`POST https://deventsang.dynv6.net:7902/run_sse`（Let's Encrypt 通配证书，IPv6），`app_name=Personal_Assistant`，`user_id=deven`，Basic 或 `POST /auth/token` Bearer；7902 代理自动设 `X-Mate-User: deven`。
- 输入仅语音（无文字输入）；输出双模式：语音 TTS + 富文本（类 CopilotKit）。
- 只存文字：声纹 embedding 会话级驻内存、不入库；服务器不落音频。

## 已确认决策（2026-12-27）

| # | 决策 | 结论 |
|---|---|---|
| D1 | 声纹 | 端侧 CAM++ 一级门控 + 服务端 VoxLock/TSE 二级精校验（服务端需求 R5） |
| D2 | 网关 | 先 App 直连 7902，不建网关；服务端降级就绪后再加 |
| D3 | 唤醒 | App 前台常驻 sherpa-onnx KWS；后续评估系统 Vocal Shortcut |
| D4 | 富文本 | 原生 SwiftStreamingMarkdown + MermaidKit |
| D5 | 图表 | MVP 仅 Markdown + Mermaid + LaTeX；服务端关闭 `/run_sse` 的 A2UI 指令（R2） |
| D6 | TTS | 系统中文 Premium/Enhanced 语音；云 TTS 留作二阶段 |
| D7 | 开发机 | 暂不买 Mac；原型走 GitHub Actions（macos-26 未签名 ipa）+ Windows Sideloadly 签名安装到 iPhone |

## 端侧技术栈

| 模块 | 选型 | 许可/体积 |
|---|---|---|
| 音频会话 | `AVAudioSession` `.playAndRecord` + `.voiceChat` + `.defaultToSpeaker` + `.allowBluetoothHFP`；`AVAudioEngine` 先接播放图，engine 停止时 `setVoiceProcessingEnabled(true)`，再装 input tap（顺序不可反，否则无 AEC） | 系统 |
| 唤醒 | sherpa-onnx KWS `zh-en-3M-2025-12-20`，`keywords.txt` 写拼音 token + 中文标签；多词长短语（≥1.2 s） | Apache-2.0，int8 ~5 MB |
| VAD/端点 | Silero VAD（sherpa-onnx 内置）；静音 800 ms（600–1200 可调）定稿 | MIT |
| 声纹一级 | CAM++ zh_en advanced ONNX（192 维，注册 3–5 s × 3 段，宽阈值）；确认用修复 ORT 2 s 跳变 bug（2026-12-23）后的导出 | Apache-2.0，28.3 MB |
| 声纹/TSE 二级 | 服务端需求（VoxLock int8 74 MB / 24 ms 或云 RTC 声纹降噪） | — |
| ASR 主路 | `SpeechAnalyzer` + `SpeechTranscriber(zh-CN, reportingOptions: [.volatileResults, .fastResults])`；`AssetInventory` 装资产后再取 `bestAvailableAudioFormat`，`AVAudioConverter` 转格式；不用 `setContext`；`isAvailable==false` 回退 `DictationTranscriber` | 系统资产 |
| ASR 降级 | 高噪/低置信/中英混说/iOS<26 → 服务端 FunASR 2-pass 或云豆包流式 2.0（R5） | — |
| TTS | `AVSpeechSynthesizer.write(_:toBufferCallback:)` → PCM 灌入同一 AVAudioEngine 的 `AVAudioPlayerNode`；`speechVoices()` 按 zh-CN + premium/enhanced 取 identifier 显式赋值（规避 iOS 26 回归）；`stopSpeaking(at: .immediate)` 打断 | 系统 |
| 富文本 | `microsoft/SwiftStreamingMarkdown` v0.7.0 + `MermaidKit` 2.13（` ```mermaid ` 围栏）+ HighlightSwift + SwiftMath | MIT |
| A2UI | MVP 不做；后续可选 `A2UISwiftUI`（Apache-2.0） | — |
| 网络 | `URLSession.bytes` 解析 SSE；`session_id` 首轮回填并持久化；超时：首字 8 s 提示、整轮 90 s、SSE 空闲 30 s | 系统 |
| 聊天壳 | 自写 SwiftUI（ScrollView + 气泡 + 流式文本 + `TimelineView` 波形 + 打断） | — |

## /run_sse 接入要点

- 请求体：`{"app_name":"Personal_Assistant","user_id":"deven","session_id":<uuid|null>,"new_message":{"role":"user","parts":[{"text":"<ASR final>"}]},"streaming":true}`。
- 事件映射：`partial=true` 文本 → 屏幕流式；`partial=false` 且 author 为 agent → 本轮最终文本，切句后入 TTS（首句 ≤15 字）；`functionCall/functionResponse` → 工具状态提示，不播文本；`author==user` 回显忽略。
- 会话列表/历史：`GET /apps/Personal_Assistant/users/deven/sessions`（经 7902）。
- `/run_sse` **无 `generate_a2ui` 工具**（只在 `/ag-ui` 注入）；富文本 = Markdown + Mermaid + LaTeX + 代码块。
- 服务端 SVG 渲染接口（经 7902）：`POST /copilot-mermaid/render`、`/copilot-d2/render`、`/copilot-infographic/render`、`/copilot-smiles/render`。

## 服务端需求（详见设计文档第 5 节）

P0：R1 `/run_sse` 可用；R2 `/run_sse` 关闭 A2UI 指令、只回 Markdown/Mermaid；R7 只存文字与合规。
P1：R3 渲染接口、R4 会话接口、R5 语音降级服务（TSE + ASR，WSS PCM 仅内存）、R8 证书/IPv6。
P2：R6 可选语音网关（凭据隔离、切句、cancel、turns.jsonl）。

## 仓库结构

- `ios/` — M0 真机探针（XcodeGen `project.yml`，iOS 26.0，SwiftUI，零第三方依赖）
- `.github/workflows/ios-unsigned-ipa.yml` — GitHub Actions `macos-26` 构建未签名 ipa（artifact：`PersonalAssistant-unsigned-ipa`）
- 任务跟踪：Gitea Issue #1（M0）

## 文档（Gitea Wiki）

- 仓库：http://deventsang.dynv6.net:8069/deven/PersonalAssistant
- Wiki：http://deventsang.dynv6.net:8069/deven/PersonalAssistant/wiki
- [语音助手设计 v2](http://deventsang.dynv6.net:8069/deven/PersonalAssistant/wiki/%E8%AF%AD%E9%9F%B3%E5%8A%A9%E6%89%8B%E8%AE%BE%E8%AE%A1v2) — 技术选型与设计 v2（当前有效，含依据、风险、决策结果）
- [会话归档 2026-12-27](http://deventsang.dynv6.net:8069/deven/PersonalAssistant/wiki/%E4%BC%9A%E8%AF%9D%E5%BD%92%E6%A1%A320261227) — 2026-12-27 会话归档
- [手机语音接入架构设计](http://deventsang.dynv6.net:8069/deven/PersonalAssistant/wiki/%E6%89%8B%E6%9C%BA%E8%AF%AD%E9%9F%B3%E6%8E%A5%E5%85%A5%E6%9E%B6%E6%9E%84%E8%AE%BE%E8%AE%A1.html) — v1 架构（A2A 上游假设已被 v2 替代）
- [嘈杂语音中特定人声识别与提取技术调研](http://deventsang.dynv6.net:8069/deven/PersonalAssistant/wiki/%E5%98%88%E6%9D%82%E8%AF%AD%E9%9F%B3%E4%B8%AD%E7%89%B9%E5%AE%9A%E4%BA%BA%E5%A3%B0%E8%AF%86%E5%88%AB%E4%B8%8E%E6%8F%90%E5%8F%96%E6%8A%80%E6%9C%AF%E8%B0%83%E7%A0%94.html) — 声纹锁定（TSE）+ 流式 ASR 调研

## 规矩

- 方案与文档一律放 Gitea，不放本地。
- 所有 Gitea 操作（读写文件、Wiki、Issue、PR、提交/推送等）一律走 Gitea MCP 工具，禁止直接使用 git 命令。
- 不引入大型依赖；优先系统框架 + 上述 MIT/Apache 库。
- 改动前先输出：需求理解 / 实施方案 / 修改文件 / 风险分析。
- 未验证项（真机实测）：SpeechTranscriber 中英混说与噪声 CER、AEC 残余回声、蓝牙 HFP tap、CAM++ 短语音 EER、VoxLock 中文、SwiftStreamingMarkdown 表格性能、MermaidKit 语法覆盖、IPv6 可达性。
