# 真机探针规范、判据与 Gitea 跟踪/决策

核验日期：2026-12-28。文档与任务跟踪只在 Gitea（Wiki + Issue）；本文件只做开发查表。

## 1. 探针设计规范（一次构建拿到判据）

- 每个探针提供：启动/停止/单次动作按钮 + 状态行 + 关键参数可调（如需）；**开始即打印配置与输入输出格式**（采样率/通道/帧数/模型路径/维度/版本）。
- 关键路径必须埋诊断日志：首包、格式、路由、tap 计数、每次配置变化与重启、耗时、样本数/时长、final 文本/相似度分数。
- 互斥资源（ASR/AEC/KWS/Speaker 共用麦克风与 AVAudioSession）在 UI/ProbeModel 层互斥，启动新探针前停掉旧的；停止时释放 session（`setActive(false, .notifyOthersOnDeactivation)`）。
- 每次只让用户点 1–2 个明确动作并说明预期日志；产物文件名带版本 `PersonalAssistant-M0.x.ipa`，App 标题同步版本（如「PA 探针 M0.2」）。
- 用户截图放项目根目录 `D:\PersonalAssistant\IMG_*.PNG`，读取后把实测数据写回 Gitea Issue，不复述长日志给用户。

## 2. 当前探针清单与通过判据

| 探针 | 文件 | 判据（真机日志） | 状态 |
|---|---|---|---|
| Keycloak 登录 | `SessionAuth.swift` + `ContentView` | 已登录（cookie 长度 >0）；`/login` → `/dashboard` 自动捕获 | PASS |
| `/run_sse` | `SSEProbe.swift` | create session 200 + run_sse 200；first partial 有值；FINAL 为中文正文且无英文 thought；总耗时 <5 s（当前网络） | PASS（M0.1） |
| SpeechTranscriber | `SpeechProbe.swift` | isAvailable=true；资产安装完成；volatile → FINAL 中文正确；target=16000Hz/1ch | PASS（M0.1） |
| TTS | `TTSProbe.swift` | zh 语音含 premium/enhanced（用户需先下载语音资产）；自动选中 `com.apple.voice.premium.zh-CN.Lili`；write 首包热 ≤0.1 s；22050Hz/1ch float32；完成回调收到 0 帧 buffer | PASS（M0.1） |
| VPIO AEC | `AudioProbe.swift` | `setVoiceProcessingEnabled` ok；config change 后重启 `engine.isRunning=true`；tap 48 kHz/1ch；播放 440Hz 时输入电平比底噪低 >55 dB；3 s 自动停，`toneActive` 归 N | PASS（M0.1） |
| KWS | `KWSProbe.swift` | 启动后日志 `started mic=48000.0Hz/1ch -> 16000Hz/1ch, keyword=你好小助手`、`tap first buffer frames=4800 fmt=48000.0Hz/1ch`；说「你好小助手」出现 `KWS: DETECTED "你好小助手" at Xs (count=1)`；stop 时 `fed` ≈ 实际时长、`taps>1`、`engineWasRunning=true`；若出现 config change 应有 `restart#N` 且 `engine.isRunning=true` | PASS（M0.2，2026-12-28：3.7s 命中，fed=6.5s taps=65） |
| CAM++ | `SpeakerProbe.swift` | `dim=192`；enroll captured ≈3 s、compute <150 ms、norm >0；verify 同人 cosine 明显高于异人（同人实测 0.768） | PASS（M0.2，阈值待实测） |
| Silero VAD / 语音闭环 | `VoiceLoopProbe.swift` | 启动后 `LOOP: started`；说「你好小助手」出现 `LOOP: KWS DETECTED` 且状态 `idle -> listening`；说话时 `VAD: speechDetected=true`，静音约 0.8 s 出现 `VAD: ENDPOINT ... dur≈语音时长`；`ASR: FINAL`/`LOOP: ASR final line` 正确；CAM++ `SPK: gate ... score`；`SSE: FINAL` → `TTS: start N chunks` → `TTS: playback finished` → 回 idle；播报中开口出现 `BARGE_IN: triggered` 并停播转 listening | 调试中（M0.3，待真机） |

参考实测（iPhone 12 / iOS 27.2.1）：ASR volatile 3.16 s→FINAL 7.05 s；TTS 冷首包 2.23 s/热 0.04 s；AEC 回声 -60→-86 dB；CAM++ 93.6 ms/76.2 ms，相似度 0.768。

## 3. 里程碑路线（供规划与 Issue 拆分）

- **M0.1** 构建链路 + SSE/ASR/TTS/AEC：PASS。
- **M0.2** sherpa-onnx 接入：KWS（PASS，2026-12-28 真机 3.7s 命中）+ CAM++（PASS，同人 cosine 0.768）。
- **M0.3** 单 VPIO 引擎集成探针：Silero VAD 端点 + SpeechTranscriber + CAM++ 门控 + TTS 同引擎播放/打断（一轮对话最小闭环）。
- **M1** 产品壳：交互状态机、会话管理/历史、Keychain、SSE 超时/取消/401、SwiftStreamingMarkdown + MermaidKit 富文本、语音壳 UI。
- **M2** 稳定与降级：弱网/蓝牙路由/来电中断、服务端 R5 语音降级、可选云 TTS、A2UI/服务端渲染（按服务端就绪）。

## 4. Gitea 操作规范

- 仓库 `deven/PersonalAssistant`，分支 `main`；任务统一 Issue #1（或按里程碑新开 Issue）。用 `issue_write` `add_comment` 追加阶段结论；用 `wiki_write` 更新 `语音助手设计v2` 的实测章节/决策。
- 文档/决策只写 Gitea Wiki，不在本地 docs 落新文档。
- 代码文件读写用 `get_file_contents` + `create_or_update_file`（多文件一次 `files` 数组，带 `sha`）；同时按 `build-ci-release.md` 同步 GitHub 镜像。
- 回填模板（简短）：日期/设备/版本 → 每项 PASS/PARTIAL/BLOCKED 与关键数字 → 根因/修复 commit → 下一步。

## 5. 已确认决策（2026-12-27，不得擅自推翻）

| # | 决策 | 结论 |
|---|---|---|
| D1 | 声纹 | 端侧 CAM++ 一级门控 + 服务端 VoxLock/TSE 二级精校验（R5） |
| D2 | 网关 | 先 App 直连 7902，不建网关；服务端降级就绪后再加 |
| D3 | 唤醒 | App 前台常驻 sherpa-onnx KWS；后续评估 Vocal Shortcut |
| D4 | 富文本 | 原生 SwiftStreamingMarkdown + MermaidKit |
| D5 | 图表 | MVP 仅 Markdown + Mermaid + LaTeX；服务端关闭 /run_sse 的 A2UI（R2） |
| D6 | TTS | 系统中文 Premium/Enhanced 语音；云 TTS 二阶段 |
| D7 | 开发机 | 不买 Mac；GitHub Actions 未签名 ipa + Windows Sideloadly |

## 6. 服务端需求（提交给平台侧）

- P0：R1 `/run_sse` 可用（扩展：支持 Keycloak access token/正式版鉴权）；R2 `/run_sse` 关 A2UI、只回 Markdown/Mermaid/LaTeX；R7 只存文字与合规（无音频文件、声纹不落库、`LOG_AUDIO` 默认 off、单独同意）。
- P1：R3 SVG 渲染接口（`/copilot-mermaid/render` 等）对 App 凭据可用；R4 会话/历史接口完善；R5 语音降级服务（WSS PCM 仅内存 → TSE+ASR，声纹会话级）；R8 证书/IPv6 可达性。
- P2：R6 可选语音网关（凭据隔离、切句、cancel、turns.jsonl）。

## 7. 未验证风险清单（真机/联调待验）

- SpeechTranscriber 中英混说（CER 20.7%）与噪声 CER；`attributeOptions` 置信度可用性。
- TTS 播放中 VPIO AEC 残余回声的打断阈值；高音量/蓝牙 HFP 切换。
- CAM++ 亚秒语音与嘈杂环境阈值；VoxLock 中文 POC。
- SwiftStreamingMarkdown 表格密集性能；MermaidKit 语法覆盖；partial 事件增量语义。
- 后台常驻监听限制（橙点、来电/闹钟抢占会话）；IPv6 不可达网络。

## 8. 合规红线

GB/T 45574-2025：声纹属敏感个人信息，需单独同意/告知；声纹 embedding 仅会话级内存、不入库、不做身份归属；服务器不落音频文件；调试录音开关默认关；只存文字与轮次元数据。
