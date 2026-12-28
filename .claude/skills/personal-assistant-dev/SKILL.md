---
name: personal-assistant-dev
description: PersonalAssistant（端侧 iOS 语音助手，SwiftUI/iOS 26+，无 Mac 走 GitHub Actions + Sideloadly）项目级开发规范与组件用法。使用本项目的任何功能/组件（KWS、声纹 CAM++、VAD、SpeechAnalyzer/SpeechTranscriber、AVSpeechSynthesizer TTS、VPIO AEC/AVAudioEngine、Keycloak SSE/会话 API、SwiftStreamingMarkdown/MermaidKit 富文本、XcodeGen/SPM/GitHub Actions/Sideloadly、Gitea MCP 同步）时，必须先加载本 skill 并严格参照其中的流程、预检清单与 references 中已核验的 API/版本/路径/命令，禁止 LLM 凭记忆瞎猜或自行编写未经核实的用法；改代码、做真机探针、构建/校验/安装未签名 ipa、排查构建或安装失败、同步 Gitea/GitHub 一律以本 skill 为准。
---

# PersonalAssistant 开发总规范

目标：每次改动一次构建成功、一次真机验证拿到判据；已知用法与坑点全部按需从 `references/` 查阅，不凭记忆猜 API。

## 1. 硬性规则

- **禁止 LLM 瞎猜**：任何功能/组件用法（API 签名、参数、路径、版本、模型文件、命令、工作流配置）必须先查本 skill 的对应 reference；reference 未覆盖时查官方文档或本地 pinned 源码，核实后把结论补录进 reference 再使用。不得凭记忆或直觉编造用法。
- 所有 Gitea 操作（读写文件、Wiki、Issue/PR、提交）只用 Gitea MCP 工具，禁止 `git` 命令；GitHub 是公开镜像，改动需同步。
- 决策/设计/调研文档只放 Gitea Wiki；问题跟踪只走 Gitea Issue/PR；不往本地写方案文档。
- 严禁把密码、PAT、cookie、Apple ID 写入仓库或 skill；凭据只在用户全局 `CLAUDE.md` 或运行时环境。
- 不引入大型依赖；优先系统框架 + 已验证的 MIT/Apache 库（见 `CLAUDE.md` 技术栈）。
- 端侧只存文字；声纹 embedding 会话级驻内存不入库；服务器不落音频。
- 改代码/文件前先给用户：**需求理解 / 实施方案 / 修改文件 / 风险分析**，再动手。

## 2. 标准工作流

1. **读本 skill 并定位 reference**（见第 4 节路由表），不要从零摸索。
2. **调研官方源**：涉及版本/API 变化时查官方文档或已 pinned 版本的源码（sherpa-onnx Swift 封装本地参考 `D:\tmp\pa_migrate\sherpa_ref\SherpaOnnx.swift`；SwiftPM checkout 在 `ios/SourcePackages` 缓存内），结论标注版本与核验日期；未实测项明确标「待真机验证」。
3. **合并诊断改动**：一次提交把修复 + 诊断日志（首包、格式、路由、tap 计数、引擎状态、耗时）一起带上，避免为了加日志反复构建。
4. **预检**（第 3 节）通过后再提交。
5. **双仓提交**：Gitea MCP 一次提交多文件 → GitHub 单 commit 同步（见 `references/build-ci-release.md`）。仅文档/skill 改动在 commit message 加 `[skip ci]`；改 workflow/脚本需触发一次 CI 验证。
6. **构建产物**：下载 artifact 为 `build/PersonalAssistant-M0.x.ipa` 后，先本地跑：
   ```bash
   python -I scripts/validate_ipa.py build/PersonalAssistant-M0.x.ipa
   ```
   失败则先修包，不要让用户装。
7. **真机验证与回填**：给出具体操作与判据（见 `references/probe-and-tracking.md`），用户反馈截图/日志后把实测数据回填 Gitea Issue #1（或新 Issue）与 Wiki。

## 3. 提交/构建前预检清单（防慢速重试）

- [ ] API 签名已对照官方文档或本地 pinned 源码（不凭记忆）：sherpa-onnx 2.0.4、iOS 26 SDK。
- [ ] `.app` 根目录不含 `Resources/`、`__MACOSX` 等保留名；模型放 `ios/PersonalAssistant/Models/` → bundle `Models/`。
- [ ] 资源路径与代码一致：`Bundle.main.resourceURL/Models/kws|campplus`；新增资源同步 `scripts/fetch_models.sh`、workflow 缓存路径、`.gitignore`。
- [ ] `ios/project.yml` 用 folder reference 打包资源目录；`Info.plist` 含 `CFBundleIdentifier: $(PRODUCT_BUNDLE_IDENTIFIER)`、所需权限描述。
- [ ] workflow：`runs-on: macos-15` + Select Xcode 26（Xcode 26.3）；用 `xcodebuild build -derivedDataPath build/DerivedData`，**不要用 `archive`**（26.3 归档校验报 Missing Bundle Identifier）；缓存 key 覆盖改动。
- [ ] 音频相关改动包含 `AVAudioEngineConfigurationChange` 监听与重建/重启（见 `references/audio-engine.md`）。
- [ ] 不在音频 tap 线程里做阻塞/长耗时/死循环操作；重活放串行队列（详见 audio reference）。
- [ ] 构建失败先拉 job log 找第一条 error/error:，对照第 5 节故障表；同一路径失败 3 次必须停下来查文档/日志。
- [ ] 排队超过 15 分钟未分配 runner 会被 GitHub 取消（无日志）→ 等待后重新 `workflow_dispatch`，不要连续 push 触发多个任务。

## 4. References 路由

| 任务/关键词 | 读哪个 |
|---|---|
| 构建 ipa、GitHub Actions、缓存、Xcode/XcodeGen、SPM、Sideloadly 安装、Gitea↔GitHub 同步、IPA 校验 | `references/build-ci-release.md` |
| AVAudioSession、AVAudioEngine、VPIO/AEC、config change、中断/路由、单 tap 分流、状态机、打断 | `references/audio-engine.md` |
| M0.3 语音主链路集成：单 VPIO 引擎接线、并发扇出、VAD→ASR 端点与 CMTime、TTS 同引擎播放、barge-in 阈值、NWPath/超时/取消 | `references/voice-pipeline-integration.md` |
| SpeechAnalyzer / SpeechTranscriber / AssetInventory / 权限、AVSpeechSynthesizer write/选音/播放 | `references/speech-asr-tts.md` |
| sherpa-onnx SwiftPM、KWS、CAM++ 声纹、Silero VAD、模型下载/SHA/路径、未来 TSE/VoxLock | `references/sherpa-onnx.md` |
| Keycloak SSO cookie、Keychain、会话接口、`/run_sse` 请求/事件映射/thought 过滤/超时/取消 | `references/platform-sse-auth.md` |
| SwiftStreamingMarkdown、MermaidKit、LaTeX、聊天壳/波形/流式 UI | `references/rich-text-ui.md` |
| 真机探针设计、判据、截图/日志判读、Issue/Wiki 回填、决策 D1–D7、服务端需求 R1–R8、合规 | `references/probe-and-tracking.md` |

## 5. 高频故障速查

| 现象 | 根因 | 修复 |
|---|---|---|
| Sideloadly 安装报 IXErrorDomain 13 `Failed to get bundle ID .../Payload/App.app` | `.app` 根目录有 `Resources/`（保留名） | 改名 `Models/` 并同步代码/脚本/缓存路径 |
| Xcode 26.3 `archive` 报 `Archive Missing Bundle Identifier` | archive 校验兼容问题 | 改用 `xcodebuild build` + DerivedData 打包 |
| CI 编译找不到 `SpeechAnalyzer`/`allowBluetoothHFP` | macos-15 默认 Xcode 16.4 | Select Xcode 26 步骤切到 `/Applications/Xcode_26*.app` |
| CI 转圈后 `cancelled` 且无日志 | 15 分钟未分到 macOS runner | 等一会 `workflow_dispatch` 重试，只保留一个运行任务 |
| KWS/引擎启动后 tap 只回调一次（fed≈0.1s） | 启动后触发 `AVAudioEngineConfigurationChange` 引擎停止 | 监听通知，重建 converter/tap 并重启引擎 |
| AEC 无声/`isRunning=false` | VPIO 启动触发 config change | 同上（已封装在 AudioProbe 模式） |
| TTS 读成粤语/忽略用户选音 | iOS 26 `AVSpeechSynthesisVoice(language:)` 回归 | 枚举 `speechVoices()` 按 `zh-CN`+premium/enhanced 取 identifier，显式 `utterance.voice =` |
| `/run_sse` 422/404 | 未先建会话或用了 snake_case `session_id` | 先 `POST .../sessions` 拿 `id`，body 用 `sessionId` |
| SSE 正文混入英文思考 | 未过滤 `parts[].thought == true` | 过滤 thought part；忽略 `author=="user"` 回显 |
| 真机 Keycloak `Invalid username or password`（PC 正常） | 手机输入法全角/空格/自动填充 | 英文键盘手动输入、关自动填充、确认无首尾空格 |
| 安装旧包 | Sideloadly 缓存/同名文件 | 产物改名 `PersonalAssistant-M0.x.ipa`，必要时先卸载旧 App |
| IPA 校验失败 | 缺模型/缺 Info.plist/非 arm64/保留目录 | 跑 `python -I scripts/validate_ipa.py <ipa>` 看具体项 |

## 6. 关键路径与命令

- 工程：`ios/project.yml`、`ios/PersonalAssistant/*.swift`；模型目录 `ios/PersonalAssistant/Models/{kws,campplus}`（gitignore）。
- 构建：GitHub `DevenTsang/PersonalAssistant` Actions `ios-unsigned-ipa.yml`（经 `http://127.0.0.1:7897` 代理）；产物下载到 `build/PersonalAssistant-M0.x.ipa`。
- 校验：`python -I scripts/validate_ipa.py <ipa>`。
- 安装：`C:\Program Files\Sideloadly\sideloadly.exe` + 免费 Apple ID（7 天重签）。
- 平台：`https://deventsang.dynv6.net:7902`；`user_id` 为 Keycloak 邮箱（如 `user@mate.local`）；Keycloak `https://deventsang.dynv6.net:8443/realms/mate`。
- 文档：Gitea Wiki `http://deventsang.dynv6.net:8069/deven/PersonalAssistant/wiki`；任务 Gitea Issue #1。
