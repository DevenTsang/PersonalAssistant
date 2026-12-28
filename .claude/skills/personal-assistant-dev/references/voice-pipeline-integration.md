# 语音主链路集成（M0.3：单 VPIO 引擎 + VAD 端点 + ASR 定稿 + 声纹门控 + TTS 打断）

核验日期：2026-12-28。本文是 M0.3 编码基线：API 已核对官方文档/源码，标注「待真机验证」的数值需用探针实测后再定稿。基础 API 见 `audio-engine.md`、`speech-asr-tts.md`、`sherpa-onnx.md`、`platform-sse-auth.md`。实现文件：`ios/PersonalAssistant/VoiceLoopProbe.swift`（M0.3 探针，ContentView「M0.3 语音闭环（单 VPIO 引擎）」区），日志前缀 `LOOP:/VAD:/BARGE:/BARGE_IN:/TTS:/SSE:/SPK:`。

## 1. 单引擎接线（唯一 AVAudioEngine，全双工）

```
AVAudioSession: .playAndRecord + mode .voiceChat + [.defaultToSpeaker, .allowBluetoothHFP]
AVAudioEngine:
  inputNode (voice processing enabled) ──tap(bus 0, 唯一)──► 串行音频队列
  AVAudioPlayerNode ──connect──► mainMixerNode ──► outputNode
```

启动顺序（顺序错则无 AEC 参考或崩溃，见 `audio-engine.md`）：
1. `setCategory/setActive`；
2. `engine.attach(player)`，**先接播放图**：`engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)`（`playbackFormat` 用固定 `AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)` 或首次 TTS PCM 经 converter 后的格式；AudioProbe 实测 44100 mono 接 mainMixer 在 iPhone 12 正常。社区反馈 macOS 26.4 通过 mixer 会报 `-10875`，若 iOS 出现则改为直连 `engine.outputNode` + 硬件格式，待真机验证）；
3. engine 停止状态下 `try engine.inputNode.setVoiceProcessingEnabled(true)`；
4. 现读 `input.outputFormat(forBus: 0)`（实测 48k/1ch）建 converter 与唯一 tap；
5. `engine.prepare()` → `try engine.start()`；启动后 0.5 s 检查 `engine.isRunning`，并保留 `AVAudioEngineConfigurationChange` 监听重建重启；
6. 退出时**先** `setVoiceProcessingEnabled(false)`（iOS 18+ 反序可能 `AURemoteIO` teardown 崩溃，社区报告）再 `engine.stop()`；`AVAudioSession.setActive(false)` 建议在停播后延迟 ~500 ms，让 AVSpeechSynthesizer 释放引用。

## 2. Tap 扇出与并发模型

- tap 回调（框架内部线程，非主线程）：**只做拷贝**——把 `AVAudioPCMBuffer` 的 float 样本复制成 `[Float]`（或预分配 ring buffer），`DispatchQueue.async` 投递到**唯一串行音频队列** `audioQueue`。回调内不做 ONNX、不做格式转换、不写 UI/日志。
- `audioQueue` 上：
  1. 用**一个**持久 `AVAudioConverter`（源 `inputFormat` → 16k mono Float32；config change 时重建）转换一次，得到 `samples16k`；
  2. 追加到 ring buffer（保留最近 ~300 ms 供 RMS/波形/barge-in）；
  3. 按当前状态分发：`idle` → KWS(+VAD 可选)；`listening` → VAD + SpeechAnalyzer（KWS 可停）；`thinking` → 仅保留 VAD/电平；`speaking` → VAD/电平用于 barge-in（不喂 ASR，避免把 TTS 录进识别）；
  4. 所有 sherpa stream（KWS/VAD）调用只在 `audioQueue` 执行，天然串行；CAM++/SSE/TTS 在各自 Task/队列，结果回主线程。
- 状态切换时（如 speaking→listening）在 `audioQueue` 上更新状态与重置 VAD/ASR 时间基准（`vad.reset(stream:)`），避免跨状态数据混入。
- 音频会话/中断/路由事件回主线程处理，再投递 `audioQueue` 执行引擎重建（见 `audio-engine.md`）。

## 3. VAD → ASR 端点管线（M0.3 核心）

配置（`sherpa-onnx.md` §5）：Silero `threshold 0.5`、`minSilenceDuration 0.8`、`minSpeechDuration 0.25`、`windowSize 512`、`maxSpeechDuration 30`；`buffer_size_in_seconds 60`。端点延迟 ≈ 0.8 s + ≤32 ms + 推理。

流程：
1. `idle`：KWS 监听；命中 → 切 `listening`：`vad.reset(stream:)`，记录本轮 `turnStartSample`（16k 累计计数）；语音提示/开始收音。
2. `listening`：`audioQueue` 上每块先 `stream.acceptWaveform(samples:sampleRate:16000)`，再 `while vad.isReady { vad.process; ... }`：
   - `vad.isSpeechDetected(stream:)` 更新「是否在说话」状态（UI 波形/超时用）；
   - `while !vad.isEmpty { let seg = vad.front(stream:); vad.pop(stream:) }` → 拿到完整语音段（`seg.samples` 16 kHz，`seg.start` 为起始样本索引）。
3. VAD 吐出语音段 = 端点：停止本段收音，进入 `finalizing`：
   - 把本段/截至当前的 16 kHz 样本全部已喂给 ASR 后，`await analyzer.finalize(through: CMTime(value: lastFedSampleIndex, timescale: 16000))`（或 `finalize(through: nil)` 定稿到已消费末尾；两者都只会等 analyzer 消费完再返回，见 §4）；
   - 等待结果流中 `isFinal == true` 且覆盖本轮文本的结果，取 `String(result.text.characters)`（过滤空串/撤回）。若 1–2 s 内无 final，走兜底（取最后 volatile 累积文本或提示重说，待真机验证）。
4. 声纹门控（与 finalize 并行）：`seg.samples` 送 CAM++（`createStream → acceptWaveform(16000) → inputFinished → compute`）。有效语音 <1.0–1.5 s 不判通过（CAM++ 亚秒 EER 高）；相似度阈值初始建议 0.5–0.6（宽阈值，同人实测 0.768，**待多人/多场景实测**）；不通过 → 丢弃本轮、提示「未识别到机主」、回 `idle`，不送平台。
5. 通过 → `thinking`：用 final 文本调 `/run_sse`（`platform-sse-auth.md`）→ `speaking`。
6. 边界：唤醒后 5–8 s 无语音（`isSpeechDetected` 一直 false）→ 回 `idle`；单句超 30 s 强制切段；`stop()`/退出时 `vad.flush` drain 后 `reset`。

注意：`SpeechAnalyzer` 只在 `listening` 喂音频时，音频时间轴会不连续 → 必须给每块传准确的 `bufferStartTime`（见 §4）。若嫌复杂，可在每轮新建 `SpeechAnalyzer`（Asset 已安装，初始化成本待真机实测）作为备选；推荐先做长期 analyzer + 时间码方案。

## 4. SpeechAnalyzer 时间码 / 多轮 / finalize（官方 API 已核）

- `AnalyzerInput(buffer: AVAudioPCMBuffer, bufferStartTime: CMTime?)`：`bufferStartTime` 是「这块音频开头的 time-code」；`nil` 表示紧接上一块（或首块从 0 开始）。CMTime 的 timescale 可不同于采样率。**buffer 不得与之前的输入重叠或回退**。
- 推荐用 16 kHz 采样索引作为全局单调时间码：`CMTime(value: Int64(sampleIndex), timescale: 16000)`。维护累计 `capturedSamples16k`；每轮 `listening` 第一块传 `CMTime(value: Int64(blockStart), timescale: 16000)`，同轮后续块可传 `nil`（连续）或同样精确的起始时间（断点恢复必须传）。转换（48k→16k）用 `AVAudioConverter` 时注意 priming/重采样会引入少量样本偏移，官方提示转换后的 start time 需准确；同一 turn 内连续块传 `nil` 最稳，断点恢复传按输出 16k 样本累计值计算的时间码。
- `finalize(through: CMTime?)`：`through` 给到该 time-code（含），若 analyzer 尚未消费到那里会**等待消费完**再定稿；传 `nil` 定稿到「最后已消费的音频」。返回后本轮 final 结果已发布到 `transcriber.results`；`volatileRange` 晚于该时间。可重复调用，不终止会话。
- 会话级结束：`finalizeAndFinishThroughEndOfInput()`（等输入序列结束并消费完）或 `cancelAndFinishNow()`（丢弃未完成工作立即结束；释放 analyzer/modules 前不必调用）。
- 结果处理：`result.text` 为空串的 volatile 表示**撤回该区间之前的 volatile 文本** → UI 要清空该区间临时文本；`isFinal == true` 后该区间不会再变。属性在 `AttributedString` 内（`.audioTimeRange`/`.transcriptionConfidence`）。
- 只有麦克风权限需要（`NSMicrophoneUsageDescription` + `AVAudioApplication.requestRecordPermission`）。

## 5. TTS 同引擎播放与切句

1. 文本来源：只播本轮**最终非 thought 文本**（`platform-sse-auth.md`：工具调用期间可能有多段 final，取最终文本；不播 partial、不播 functionCall 状态）。为降低首字延迟，可对已到达的 final 尾部做增量切句，但实现上先保证整轮 final 后朗读（M0.3 简单优先）。
2. 切句器：按中文标点 `。！？；，、\n` 切，首句 ≤15 字（尽快开口），后续每句 20–30 字；保留标点；数字/英文不拆。
3. 合成→播放：
   - `let u = AVSpeechUtterance(string: chunk); u.voice = bestZhVoice()`（按 identifier）；`synth.write(u) { pcm in ... }`；
   - 回调里读 `pcm.format`（实测 22050/1ch/Float32，不可假设），用 per-turn `AVAudioConverter` 转成 `playbackFormat` 后 `player.scheduleBuffer(buf, at: nil, options: [], completionCallbackType: .dataPlayedBack) { _ in ... }`；
   - 每句带 `turnId/generation`；打断后到达的迟到 buffer 直接丢弃；
   - `didFinish` delegate 表示某句合成结束（长文本内部 `frameLength==0` 可能出现在 chunk 边界）；全部句子 `dataPlayedBack` 回调完成且队列空 → 本轮播报结束。
   - 预热：进入前台/开始监听前用短句 `write` 丢弃 buffer。
4. 打断（barge-in）：`synth.stopSpeaking(at: .immediate)` → `player.stop()`（其排队 buffer completion 会回调，按取消处理）→ 取消 SSE Task → 清空 TTS 队列 → 切 `listening`（重新开始 VAD/ASR 新一轮），后续 0.5 s 内抑制 KWS 重触发。

## 6. Barge-in 判定与残余回声（目标值，待真机实测）

- VPIO 是输出信号减法，不是自适应房间 AEC；稳态抑制 >55 dB（实测），但**播放开始/结束瞬间与尾音**有残余回声（实测 onset -29 dB；房间混响尾 100–300 ms + 输出延迟 10–60 ms，社区建议播放结束后 500–800 ms 静音门）。
- 初始参数（写进探针日志，真机调参）：
  - 播放开始后 **300–500 ms 内不判打断**（等待 VPIO 收敛与 onset 消散）；
  - 播放结束（最后一句 dataPlayedBack）后 **500–800 ms 内不判打断**（尾音/回声门）；
  - 打断条件：VAD `isSpeechDetected == true` **连续 ≥200–300 ms**，且 16k RMS 或能量高于「当前残余回声底噪 + 10–15 dB」；播放期间 VAD `threshold` 可临时提到 0.5–0.6（待验证）；
  - 播放中只把 VAD/电平接给 barge-in 判定，不喂 ASR/KWS；打断后立刻停播并转到 `listening`（用户说的同一句话继续被 ASR 收音；注意此时 ASR 需从打断前 ~300 ms 的环形缓冲补喂，避免吞掉开头，或提示用户重说——M0.3 先做后者也可）。
- 建议 M0.3 探针同时记录：`TTS: playing ...`、每秒 `in=XX dB vad=Y`、`BARGE_IN: triggered (rms=.., sustained=..ms, sinceStart=..ms, sinceEnd=..ms)`，用于定阈值。

## 7. 网络健壮性（NWPathMonitor / 超时 / 取消 / 401）

- **IPv6 可达性**：平台仅 IPv6。`import Network; let monitor = NWPathMonitor(); monitor.pathUpdateHandler = { path in ... }; monitor.start(queue: monitorQueue)`：
  - `path.status == .satisfied` 才认为有网（`.unsatisfied` / `.requiresConnection` 直接提示离线）；
  - `path.supportsIPv6`（iOS 13+）为 false 时提示「当前网络不支持 IPv6，平台不可达」，不进 `/run_sse` 重试；
  - `path.usesInterfaceType(.wifi/.cellular/.wiredEthernet)`、`isExpensive/isConstrained` 用于日志/降级提示。
- **超时**（`URLSessionConfiguration`）：`timeoutIntervalForRequest = 30`（资源空闲间隔）、`timeoutIntervalForResource = 90`（整轮上限）；首字 8 s 由业务计时器提示「稍等」（不取消）；SSE **空闲 30 s** 需自建 watchdog：每收到一行重置 `lastEventAt`，独立 Task 每 1 s 检查 `now - lastEventAt > 30` 则取消等待 Task；总时长 90 s 同样由 watchdog 取消。
- **取消**：`URLSession.bytes(for:)` 的迭代在包含它的 `Task` 被 `cancel()` 后会抛 `CancellationError`/`URLError.cancelled` 并关闭连接；保存 `streamTask`，打断时 `streamTask.cancel()`，`catch is CancellationError` 静默处理。
- **401**：清 Keychain cookie → 弹 Keycloak 登录页 → 重登后需重新 `POST sessions` 建会话（旧 session 可能仍有效但保守重建）。
- **重试**：`POST /run_sse` 非幂等，不自动重试；创建会话/GET 列表最多 1 次重试（间隔 1 s）；网络错误 2 s 内多次失败直接向用户报错，不静默循环。
- **实现建议**：把网络层收敛为一个 `ChatService`（actor 或 @MainActor class），对外 `createSession() / send(text:sessionId:) -> AsyncThrowingStream<TurnEvent, Error>`；打断用 Task 取消。

## 8. M0.3 验收判据（真机）

1. 单引擎同时：KWS 待机命中 → listening 收音；说一句中文，VAD 静音 0.8 s 后定稿，ASR final 文本正确（≤1 s 内出现）。
2. CAM++ 门控：机主通过；重放/他人语音被拒（至少一次负例）。
3. `/run_sse` 收到回复 → TTS 逐句播报且无回声自触发（播报中 `DETECTED`/误打断=0）。
4. 播报中开口打断：300–500 ms 内停播、SSE 取消、切回收音，日志有 `BARGE_IN`。
5. 断网/无 IPv6 提示明确；401 能引导重登。
