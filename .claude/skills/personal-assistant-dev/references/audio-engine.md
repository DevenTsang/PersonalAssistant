# 音频引擎与 AEC（AVAudioSession / AVAudioEngine / VPIO / 状态机）

核验日期：2026-12-28。M0.1 真机实测（iPhone 12 / iOS 27.2.1）+ 官方文档。源码参考：`ios/PersonalAssistant/AudioProbe.swift`（已验证模式）、`AudioUtil.swift`、`SpeechProbe.swift`、`KWSProbe.swift`。

## 1. 已验证的 VPIO / AEC 启动顺序

1. `AVAudioSession.sharedInstance()` → `setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])` → `setActive(true)`。
2. 先接播放图：`engine.attach(player)` → `engine.connect(player, to: engine.mainMixerNode, format: toneFormat)`（在 engine 未启动时做好）。
3. engine 停止状态下对输入节点开启语音处理：`try engine.inputNode.setVoiceProcessingEnabled(true)`（顺序错会拿不到 AEC 参考）。官方约束（AVAudioIONode.h）：**只能在 engine 停止时开关**；对任一 IO 节点开启会自动同步另一个 IO 节点；开启后输入输出格式必须一致且只能在停止时变化 → toggle **之后**重新读 `input.outputFormat(forBus: 0)` 再建图。
4. 读 `input.outputFormat(forBus: 0)`，安装唯一的 input tap（`installTap(onBus: 0, bufferSize: 1024/1600/4096, format: inputFormat)`）。
5. `engine.prepare()` → `try engine.start()`。启动后短时间内检查一次 `engine.isRunning`：config change 通知不保证每次都送达；即使通知到达，不要在处理函数里释放 engine（通知在内部队列回调，可能死锁），只做主线程延迟重建。

### 关键坑：AVAudioEngineConfigurationChange 会停引擎
`setVoiceProcessingEnabled(true)` 后启动会触发 `.AVAudioEngineConfigurationChange`，`engine.isRunning` 变 false（AEC 无声、KWS tap 只回调一次的直接根因）。**所有使用 input tap 的 Probe/引擎都必须监听并自动重建重启**（AudioProbe 模式，实测 AEC 与 KWS 都遇到）：

```swift
configObserver = NotificationCenter.default.addObserver(
  forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
    self?.handleConfigurationChange()   // 记录 running / engine.isRunning
}
// handle: 0.2 s 延迟后，若 running 且 engine.isRunning 则 stop；
// 重新读 input.outputFormat(forBus: 0)、重建 AVAudioConverter、removeTap+installTap、prepare、start；
// 最多重试 5 次；本探针本地状态（fedSamples/detections）不重置。
```

实测（AudioProbe）：`configuration change #1 (engine.isRunning=false)` → `engine restarted after config change, engine.isRunning=true`；tap 首包 `4800 frames 48000Hz/1ch`；底噪 -61~-64 dB；播放 440 Hz 3 s 时输入 -86~-88 dB → 回声抑制 >55 dB；用户说话峰值 -37~-52 dB 仍可检测。

### 其它已踩坑
- `AVAudioPlayerNode.isPlaying` 在 buffer 播完后仍为 true → 不要用它判结束；用 `scheduleBuffer(..., completionHandler:)` + 超时兜底显式 `player.stop()`，维护自己的 `toneActive/playing` 状态。需要精确「播完」用 `completionCallbackType: .dataPlayedBack`（计入设备延迟）；`player.stop()` 会触发已排队 buffer 的 completion，回调里按取消处理。
- 引擎可能已停止：播放前检查 `engine.isRunning`，停了先重启再 `player.play()`。
- 录音/播放结束：`input.removeTap(onBus: 0)`、`engine.stop()`、移除通知监听、`setActive(false, options: .notifyOthersOnDeactivation)`。
- 采样率：`input.outputFormat(forBus: 0)` 实测 48000 Hz/1ch（.playAndRecord）；某些测量模式下可能报告 16 kHz，代码不要硬编码 48k。转换一律按 `input.outputFormat` 现取现建。
- input tap 官方约束：每个 bus 只能装一个 tap；`format` 必须与 bus 输出格式一致（否则互相覆盖）；框架可能在非主线程回调 tap；`bufferSize` 只是建议值；tap 回调里要异步传递就先把 `AVAudioPCMBuffer` 内容拷贝出来（回调返回后 buffer 生命周期不受控）；iOS 27 新增 `installAudioTap` 并弃用 `installTap`，部署目标 iOS 26 继续用 `installTap`。
- 模式/选项：`.voiceChat` 是 mode（不是 category），会自动加 `allowBluetoothHFP` 并把路由限制为语音通话适用设备，且只有配合 `AVAudioEngine.setVoiceProcessingEnabled(true)` 才启用系统 AEC/AGC；`.measurement` 关闭系统动态处理（用于原始测量/声纹注册，不是对话主链路）。`.defaultToSpeaker` 会**始终走扬声器**（即使插了耳机/蓝牙，Apple 文档：路由保持内置麦克风与扬声器）——蓝牙耳机场景需实测并按路由决定是否去掉该选项。
- VPIO 本质是「输出信号减法」而非自适应房间 AEC（Apple DTS 论坛确认）：稳态抑制 >55 dB，但播放开始/结束的尾音与混响残留（房间尾 100–300 ms + 输出延迟 10–60 ms）会留在输入；barge-in 必须加应用层静音门/持续判定（见 `voice-pipeline-integration.md` §6）。社区坑：iOS 18+ 关闭时先 `setVoiceProcessingEnabled(false)` 再 `engine.stop()`，反序可能 `AURemoteIO` teardown 崩溃（待真机验证）；停播后延迟 ~500 ms 再 `setActive(false)`。
- 播放节点接线：`player → mainMixerNode` 时格式用固定播放格式（如 48k mono）或 TTS 转换后格式；若遇到 `-10875` 初始化失败，改为 `player → outputNode` 并匹配硬件格式（社区经验，iPhone 12 当前探针走 mainMixer 正常）。

## 2. AVAudioConverter 统一转换（已验证）

```swift
static func convert(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
  let ratio = format.sampleRate / buffer.format.sampleRate
  let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 4
  guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
  var error: NSError?; var supplied = false
  let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
    if supplied { outStatus.pointee = .noDataNow; return nil }
    supplied = true; outStatus.pointee = .haveData; return buffer
  }
  converter.convert(to: out, error: &error, withInputFrom: inputBlock)
  return error == nil ? out : nil
}
```

- 每个源格式一个 `AVAudioConverter`（有状态）；格式变化（config change）必须重建 converter。
- 统一目标：`AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)`（Float32 非交错）供 KWS/VAD/CAM++/SpeechAnalyzer 使用。

## 3. 目标集成架构（M0.3 待实现）

**单引擎、单 tap、扇出**（AVAudioEngine 每个 bus 只能装一个 tap，ASR/AEC/KWS/Speaker 不可各建引擎互相抢占）：

```
AVAudioSession (.playAndRecord + .voiceChat + .defaultToSpeaker + .allowBluetoothHFP)
AVAudioEngine (VPIO enabled input, 1x AVAudioPlayerNode → mainMixer)
  input tap (48k mono) ──► [tap 线程只做拷贝] ──► 串行音频队列
        ├─ 转 16k mono Float32（一份）
        ├─ 环形缓冲（最近 ~300 ms）用于 RMS/波形/打断判定
        ├─ KWS feed（唤醒监听时）
        ├─ VAD feed（收音/播报打断判定）
        ├─ CAM++（按语音段取样本）
        └─ SpeechAnalyzer 输入流 AnalyzerInput（收音时）
  AVAudioPlayerNode（TTS PCM 22050→engine 格式，AEC 参考）
```

- **tap 回调在实时线程**：禁止在其中做推理/加锁重活/日志刷屏；KWS decode、VAD process、环形缓冲写入、AsyncStream yield 全放同一个串行队列（或 ring buffer + dispatch）。当前探针里 KWS 直接在 tap 回调 decode 是可运行但不推荐，集成时改串行队列，且所有 sherpa stream 调用串行化。
- 模式切换：唤醒监听（KWS 常驻 + VAD 可选）→ 唤醒命中 → 收音（VAD 端点）→ 定稿（ASR final + CAM++ 过门控）→ 等待 SSE → 播报（逐句 TTS，同时 VAD/电平检测打断）→ 回到待机。
- 播放与收音同时进行（VPIO 提供 AEC）：TTS 播放中 VAD 仍工作用于 barge-in；注意开头几百毫秒回声残留（实测 onset -29 dB），打断判定需连续≥2 个窗口/200–300 ms 且阈值高于残余回声；打断后 0.5 s 内抑制唤醒重触发。
- 停止顺序：`synth.stopSpeaking(at: .immediate)` → `player.stop()` → 取消 SSE Task → 清播放队列 → 切状态；TTS 生成端（`write` 回调）在取消后可能还有尾部 buffer，需按 generation/turn id 丢弃。

### 中断 / 路由 / 前后台（集成必做）
- `AVAudioSession.interruptionNotification`（主线程回调）：`userInfo[AVAudioSessionInterruptionTypeKey]`（UInt）`.began` → 立即停 TTS/播放/SSE/引擎并转待机；`.ended` 时 `AVAudioSessionInterruptionOptionKey` 含 `.shouldResume` → `setActive(true)` + 重启引擎（不自动续播，回待机更稳妥）；`AVAudioSessionInterruptionWasSuspendedKey == true`（App 挂起被系统回收会话）不要自动恢复。iOS 27 起旧 interruption 通知/键被弃用（改用 `didBecomeInactive/didBecomeActive` + `deactivationContextKey`、`resumptionRecommendationNotification`）；部署 iOS 26 用旧 API，升 27 时用 `if #available(iOS 27, *)` 适配。
- `AVAudioSession.routeChangeNotification`（**非主线程回调**，切主队列处理）：`AVAudioSessionRouteChangeReasonKey`（UInt，`AVAudioSession.RouteChangeReason`）+ `AVAudioSessionRouteChangePreviousRouteKey`；`.oldDeviceUnavailable` 暂停播放；`.routeConfigurationChange`/`.newDeviceAvailable`/`.categoryChange` 或端口类型/采样率变化 → 重建 converter/tap/重启引擎；蓝牙 A2DP↔HFP 切换会卡主线程，先停播再切。
- `AVAudioSession.mediaServicesWereResetNotification`（主线程，无 userInfo）：重建 session/engine/探测器/TTS；官方要求不要自动恢复播放/录音，等用户操作（回待机）。
- 前后台：`scenePhase` 变化时停引擎、停 TTS、停 KWS；仅前台监听（D3），避免后台橙点与被系统回收。
- 权限：`AVAudioApplication.requestRecordPermission`（async 包装）；`Info.plist` 必须有 `NSMicrophoneUsageDescription`（缺失直接终止 App）。SpeechAnalyzer 只需麦克风权限；`NSSpeechRecognitionUsageDescription`/`SFSpeechRecognizer.requestAuthorization` 仅旧 `SFSpeechRecognizer` 兜底才需要。

## 4. 交互状态机（M0.3/M1 实现目标）

```
idle(待机, KWS 监听)
  └─ KWS 命中 → listening(收音: VAD + ASR volatile/final)
        ├─ VAD 静音 800ms 定稿 → finalizing（ASR final；CAM++ 门控）
        │     ├─ 声纹不通过 → 丢弃本轮，提示「未识别到机主」，回 idle
        │     └─ 通过 → thinking（POST /run_sse）
        │           ├─ 首字 8s 无响应 → 提示「稍等」；90s 总超时 / 30s 空闲 → 结束回 idle
        │           ├─ 取消/打断 → cancel SSE + 停 TTS → listening
        │           └─ 文本流 → speaking（屏幕流式；切句≤15字入 TTS 队列）
        │                 └─ 播报中 VAD 检测用户开口（持续≥200–300ms）→ barge-in：停播+取消 SSE → listening
        └─ 超过 maxSpeechDuration（如 30s）→ 强制切分/结束本轮
```

- VAD 参数见 `sherpa-onnx.md`；ASR 用法见 `speech-asr-tts.md`。
- 状态变化/打断/超时都写 `ProbeLog` 便于真机定位，日志格式 `AEC:`/`KWS:`/`ASR:`/`TTS:`/`SSE:`/`SPK:`/`VAD:` 前缀保持一致。

来源：Issue #1 实测评论（M0.1/M0.2）、`AudioProbe.swift`、`KWSProbe.swift`、Apple AVAudioEngine / AVAudioSession 文档。
