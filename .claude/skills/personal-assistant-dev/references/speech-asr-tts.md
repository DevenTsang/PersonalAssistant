# 语音识别（SpeechAnalyzer）与语音合成（AVSpeechSynthesizer）

核验日期：2026-12-28。M0.1 真机实测（iPhone 12 / iOS 27.2.1，Xcode 26.3 构建，iOS 26.2 SDK）。源码参考：`SpeechProbe.swift`、`TTSProbe.swift`。

## 1. SpeechAnalyzer / SpeechTranscriber（端侧流式 ASR，主路）

### 已验证用法
```swift
guard SpeechTranscriber.isAvailable else { fallback to DictationTranscriber / 服务端降级 }
let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "zh-CN"))  // zh_CN
let transcriber = SpeechTranscriber(
  locale: locale,
  transcriptionOptions: [],
  reportingOptions: [.volatileResults, .fastResults],
  attributeOptions: [.audioTimeRange])            // 需要置信度时加 .transcriptionConfidence（属性在 AttributedString 中）
// 1) 安装/确认系统资产
if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
  try await req.downloadAndInstall()
}
// 2) 取模块最佳输入格式（实测 16000 Hz / 1ch）
let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
// 3) 启动
let analyzer = SpeechAnalyzer(modules: [transcriber])
let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
resultsTask = Task {
  for try await result in transcriber.results {
    let piece = String(result.text.characters)
    // result.isFinal == false → volatile；true → final
  }
}
input.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { buffer, _ in
  if let converted = AudioUtil.convert(buffer, using: converter, to: target) {
    continuation.yield(AnalyzerInput(buffer: converted))
  }
}
try engine.start()
try await analyzer.start(inputSequence: stream)
// 4) 停止
engine.inputNode.removeTap(onBus: 0); engine.stop()
continuation.finish()
try await analyzer.finalizeAndFinishThroughEndOfInput()
resultsTask?.cancel()
```

### 实测数据与结论
- `SpeechTranscriber.isAvailable=true`、`supportedLocale(zh-CN)=zh_CN`、资产已安装（首次约 30 s 下载，需网络）。
- 麦克风 48000 Hz/1ch → `AVAudioConverter` → 16000 Hz/1ch → volatile 增量 3.16 s「喂」/4.14 s「喂喂」/5.04 s「喂喂喂」→ FINAL 7.05 s「喂喂喂。」。
- 纯中文 CER 7.97–9.3%（评测数据）；中英混说 CER 20.7% 是短板，噪声会放大错误 → 高噪/低置信/混说降级服务端（R5，二阶段）。
- `setContext` 在 26.x 实测报错（Invalid JIT profile），不用；`SpeechDetector` 在 iOS 26 有 SpeechModule 缺陷且吞短句，不用（端点用 Silero VAD）。
- **端点不要依赖 `isFinal`**：final 需真实停顿，可能晚 1–2 s；用 VAD 静音 800 ms 定稿，定稿后调用 `analyzer.finalize(through: nil)` 取得当前轮 final（见下文「多轮复用」；实测耗时待真机验证）。
- **多轮复用（官方 API）**：`SpeechAnalyzer` 同一时刻只能分析一个输入序列，但可长期保留「一个 analyzer + 一个长期存活的 `AsyncStream<AnalyzerInput>`」；每轮结束时 `await analyzer.finalize(through: lastConsumedTime)`（`nil` = 到已消费末尾）产出本轮 final，**不要每轮调 `finish`/`finalizeAndFinishThroughEndOfInput`**（会终结 result 流，只能重建 analyzer）。整体结束/释放时 `finalizeAndFinishThroughEndOfInput()` 或 `cancelAndFinishNow()`。也可在 `finalize(through:)` 后再 `start(inputSequence:)` 新序列。时间码/断点恢复的 `AnalyzerInput(buffer:bufferStartTime:)` 与 `finalize(through:)` 语义见 `voice-pipeline-integration.md` §4。
- `SpeechTranscriber.Result`：`text: AttributedString`（**volatile 区间收到空串表示撤回之前该区间的 volatile 结果**，UI 要据此清空临时文本）；`alternatives`；`range: CMTimeRange`；`isFinal`（true 后该区间不会再变）；属性在 `AttributedString` 内，`.transcriptionConfidence` 为可选 `ResultAttributeOption`（`ConfidenceAttribute`），可用 `rangeOfAudioTimeRangeAttributes(intersecting:)` 做时间/文本映射；preset 也可直接用 `.timeIndexedProgressiveTranscription`（= volatile + fast + audioTimeRange）。
- `bestAvailableAudioFormat(compatibleWith:)` 在资产未安装时返回 `nil`，且 analyzer **不做隐式重采样/声道转换**，必须 `AVAudioConverter` 转成该格式再 `AnalyzerInput(buffer:)`（iOS 27 有 `AnalyzerInputConverter` / `CaptureInputSequenceProvider`，部署 26 用现有方式）。
- 权限：SpeechAnalyzer/SpeechTranscriber/DictationTranscriber **只需要麦克风权限**：Info.plist `NSMicrophoneUsageDescription` + `AVAudioApplication.requestRecordPermission`；`NSMicrophoneUsageDescription` 缺失会直接终止 App。`NSSpeechRecognitionUsageDescription` + `SFSpeechRecognizer.requestAuthorization` 仅在使用旧 `SFSpeechRecognizer` 兜底时必需（当前探针沿用调用无副作用，生产可去掉）。
- `DictationTranscriber`（iOS 26 同框架，语音听写同款模型）作为 `SpeechTranscriber.isAvailable == false` 或 locale 不支持时的回退，同样走 AssetInventory；不支持仅网络可用的 locale。
- 降级：`SpeechTranscriber.isAvailable == false` 时回退 `DictationTranscriber`，或服务端 FunASR/云豆包（R5）。

## 2. AVSpeechSynthesizer（系统中文 TTS）

### 选音（iOS 26 回归规避）
```swift
func bestZhVoice() -> AVSpeechSynthesisVoice? {
  let voices = AVSpeechSynthesisVoice.speechVoices()
  return voices.first { $0.language == "zh-CN" && $0.quality == .premium }
      ?? voices.first { $0.language == "zh-CN" && $0.quality == .enhanced }
      ?? voices.first { $0.language == "zh-CN" }
      ?? voices.first { $0.language.hasPrefix("zh") }
}
let u = AVSpeechUtterance(string: text)
u.voice = bestZhVoice() ?? AVSpeechSynthesisVoice(language: "zh-CN")   // AVSpeechUtterance 没有 language 属性
```
- 必须用户手动下载语音资产：设置 → 无障碍 → 阅读与朗读 → 声音 → 中文（下载 Enhanced/Premium）。下载前只有 default；下载后实测 38 个 zh 语音，自动选中 `com.apple.voice.premium.zh-CN.Lili`。
- 不要依赖 `AVSpeechSynthesisVoice(language:)` 选音（26.0 有普通话读粤语的回归）。

### PCM 合成（`write(_:toBufferCallback:)`）
```swift
synth.write(utterance) { buffer in
  guard let pcm = buffer as? AVAudioPCMBuffer else { return }
  if pcm.frameLength == 0 { /* 结束哨兵：本次合成完成 */ return }
  // pcm.format: 22050 Hz / 1ch / Float32 非交错（实测）
  // 转换到 engine/mainMixer 格式后 scheduleBuffer 到同一 VPIO AVAudioEngine 的 AVAudioPlayerNode
}
```
- 实测（Lili premium）：首包冷 2.234 s / 热 0.042 s；261 buffers / 66518 frames，总合成热 0.128 s；本机实测 buffer 为 22050 Hz/1ch/Float32（`fmt=3`），但**不要把 float32 当契约**——社区报告不同语音/系统可能返回 Int16，必须读 `pcm.format` 后再转换（`AVAudioConverter` 或 mixer 自动转换）。
- 结束判定：`frameLength == 0` 约定为本次 write 结束（长文本内部 chunk 边界也可能出现空 buffer）；权威结束用 `AVSpeechSynthesizerDelegate.speechSynthesizer(_:didFinish:)`；播放完成用 `player.scheduleBuffer(_:at:options:completionCallbackType: .dataPlayedBack)`（计入引擎/设备延迟；`.dataConsumed`/`.dataRendered` 不代表听完）；`player.stop()` 会让已排队 buffer 的 completion 触发，回调里要当「取消」处理。
- 预热：App 启动/进入前台后用短文本 `write` 一次并丢弃 buffer，避免首句冷启动 2 s 延迟；`AVSpeechSynthesizer` 实例必须保活（释放后停止产出 buffer），voice 列表缓存。
- 播报切句：首句 ≤15 字（先出第一句尽快开口），后续按标点切句喂 TTS 队列；只播 `partial=false` 最终文本（不播 thought、不播工具状态）。
- **播放到同一 VPIO engine**（AEC 参考，见 `audio-engine.md`）：`engine.connect(player, to: engine.mainMixerNode, format: pcm.format)` 可让 `AVAudioMixerNode` 接受任意采样率/声道并完成转换（22050 mono → 硬件 48k）；或自己 `AVAudioConverter` 转换后再 schedule。每个 turn 维护 generation/turnId，取消后迟到的 write buffer 丢弃。
- 打断：`synth.stopSpeaking(at: .immediate)`（取消并清空合成队列）+ `player.stop()`（清空已排队播放） + 取消 SSE；打断后 0.5 s 内不重触发唤醒。iOS 15+ 反馈 `stopSpeaking` 后 delegate 可能回调 `didFinish` 而非 `didCancel`，不能靠 delegate 区分正常结束/被打断。
- 会话/系统事件：来电/闹钟打断按 AVAudioSession interruption 处理；蓝牙切换先停播。
- 云端 TTS（火山等）留二阶段（D6）。

## 3. 集成时必验项

- AVSpeech 的 write 回调与 stopSpeaking 的竞态：取消后是否仍收到 buffer/结束哨兵（用 turnId 过滤）。
- TTS 播报期间 VPIO AEC 残余回声是否触发 VAD 假阳性；打断阈值（能量/持续时间）。
- ASR 中英混说、噪声环境 CER；SpeechTranscriber 置信度属性（`transcriptionConfidence`）是否可用并用于降级判定。
- `SpeechAnalyzer` 多轮复用/重建耗时与首字延迟。
