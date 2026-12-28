# sherpa-onnx（端侧 KWS / 声纹 / VAD）

核验日期：2026-12-28。版本 pinned：SwiftPM `sherpa-onnx` `exactVersion: 2.0.4`（静态 xcframework，`import SherpaOnnx`，product `sherpa-onnx`）。Swift 封装源码参考：`D:\tmp\pa_migrate\sherpa_ref\SherpaOnnx.swift`（2.0.4；新机器可从 SwiftPM checkout `ios/SourcePackages/checkouts/sherpa-onnx` 中找同名文件）。

## 1. 模型与路径

- 目录：源码 `ios/PersonalAssistant/Models/{kws,campplus,vad}`（gitignore），bundle 内 `PersonalAssistant.app/Models/...`；**不能叫 `Resources/`**（iOS 安装报 Missing bundle ID）。
- 代码取路径：`Bundle.main.resourceURL?.appendingPathComponent("Models/kws")` 等，再 `FileManager.default.fileExists` 校验。
- 下载统一放 `scripts/fetch_models.sh`（幂等），workflow 缓存 `ios/PersonalAssistant/Models`。

| 模型 | 文件 | 大小/SHA-256 | 来源 |
|---|---|---|---|
| KWS zipformer zh-en 3M | `kws/encoder.int8.onnx` `decoder.onnx` `joiner.int8.onnx` `tokens.txt` `keywords.txt` | — | release `kws-models/sherpa-onnx-kws-zipformer-zh-en-3M-2025-12-20.tar.bz2`，原文件名 `encoder-epoch-13-avg-2-chunk-16-left-64.int8.onnx` 等，需改名 |
| CAM++ 声纹 | `campplus/campplus_zh_en_advanced.onnx` | 28,281,165 B；`53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b` | release `speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx` |
| Silero VAD（M0.3 已接入） | `vad/silero_vad.onnx` | 629 KB（643,854 B）；SHA-256 `9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6`（2026-12-28 实际下载核验） | `https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx`，仅支持 16 kHz，无需其他文件；`fetch_models.sh` 下载并校验，`validate_ipa.py` 必检 |

`keywords.txt` 格式：每行「拼音 token + `@中文标签`」，例如 `n ǐ h ǎo x iǎo zh ù sh ǒu @你好小助手`（48 字节）。

## 2. 通用约束

- **不要在 AVAudioEngine tap 线程做推理**：tap 里只做格式转换/拷贝，把 16 kHz 单声道 Float32 块投递到**串行队列**（每个 Wrapper/stream 的所有调用必须串行）。
- 同一个 Wrapper 的 stream 不要跨线程并发调用；不同 stream 可并发但模型推理内部串行。
- 麦克风输入先 `AVAudioConverter` 转 16 kHz mono Float32（`AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)`），KWS/VAD/CAM++/ASR 共用同一份转换结果。
- 引擎启动后需监听 `AVAudioEngineConfigurationChange` 并重建 tap/重启（见 `audio-engine.md`），否则可能只收到 1 个 buffer。

## 3. KWS（唤醒）

精确 API（2.0.4）：

```swift
let transducer = sherpaOnnxOnlineTransducerModelConfig(encoder: encoder, decoder: decoder, joiner: joiner)
let modelConfig = sherpaOnnxOnlineModelConfig(tokens: tokens, transducer: transducer, numThreads: 1)
let featConfig = sherpaOnnxFeatureConfig(sampleRate: 16000, featureDim: 80)
var config = sherpaOnnxKeywordSpotterConfig(
  featConfig: featConfig, modelConfig: modelConfig, keywordsFile: keywords,
  maxActivePaths: 4, numTrailingBlanks: 1, keywordsScore: 1.0, keywordsThreshold: 0.25)
let spotter = SherpaOnnxKeywordSpotterWrapper(config: &config)
// 喂 16k Float32 样本
spotter.acceptWaveform(samples: samples)       // sampleRate 默认 16000
while spotter.isReady() {
  spotter.decode()
  let kw = spotter.getResult().keyword         // 空串表示未命中
  if !kw.isEmpty { spotter.reset() }           // 命中后必须 reset
}
```

- 触发检测建议关键词用 ≥1.2 s 多词短语（「你好小助手」）；仅前台监听（后台 audio 会话 + 橙点风险，D3）。
- 实测状态（2026-12-28，iPhone 12 / iOS 27.2.1）：**PASS**。首版 40 s 只喂入 0.1 s → 根因是 engine 启动后 config change 停止；加通知监听重建/重启后复测：`route outputs=Speaker:扬声器`、`started mic=48000.0Hz/1ch -> 16000Hz/1ch`、`tap first buffer frames=4800 fmt=48000.0Hz/1ch`、`DETECTED "你好小助手" at 3.7s (count=1)`、`stopped (fed=6.5s, detections=1, taps=65, engineWasRunning=true)`。注意路由稳定时 config change 不一定触发，但监听必须保留。
- 诊断日志应包含：route outputs、tap first buffer frames/format、config change、restart#N、stop 时 fed/taps/engineWasRunning。

## 4. CAM++ 声纹（一级门控）

```swift
var cfg = sherpaOnnxSpeakerEmbeddingExtractorConfig(model: modelPath, numThreads: 1)
let extractor = SherpaOnnxSpeakerEmbeddingExtractorWrapper(config: &cfg)   // dim=192
let stream = extractor.createStream()
stream.acceptWaveform(samples: samples16k, sampleRate: 16000)
stream.inputFinished()
let emb = extractor.compute(stream: stream)     // [Float]，未 ready 返回 []
```

- 实测（iPhone 12 / iOS 27.2.1，2026-12-28）：extractor dim=192；enroll 3.09 s 音频、compute **93.6 ms**、norm 7.774；verify 2.49 s、compute **76.2 ms**、norm 8.261；同人 cosine **0.768**。embedding 只驻内存不入库。
- 产品用法：注册 3–5 s × 3 段取平均，宽阈值门控（CAM++ 亚秒语音 EER 高，<1 s 不判）；不通过本轮丢弃、不送平台；高噪/低置信再走服务端二级精校验（R5）。
- 录 3 s 期间统计实际采集时长（`samples.count/16000`）与耗时，注意首/尾缓冲损失。

## 5. Silero VAD（M0.3 已接入 `VoiceLoopProbe.swift`，待真机验证端点参数）

```swift
let silero = sherpaOnnxSileroVadModelConfig(
  model: modelPath,
  threshold: 0.5,              // 回声风险高时保持 >=0.5；官方示例 0.25
  minSilenceDuration: 0.8,     // 端点：静音 0.8 s 定稿（设计值 600–1200 可调）
  minSpeechDuration: 0.25,     // 默认 0.5 会吞「停」等短指令
  windowSize: 512,             // @16k = 32 ms
  maxSpeechDuration: 30.0)
var vadConfig = sherpaOnnxVadModelConfig(sileroVad: silero, sampleRate: 16000, numThreads: 1, provider: "cpu", debug: 0)
let vad = SherpaOnnxVoiceActivityDetectorWrapper(config: &vadConfig, buffer_size_in_seconds: 60)

// 推荐用 per-stream API（2.0.4 非弃用）；同一串行队列调用
let stream = vad.createStream()
stream.acceptWaveform(samples: chunk, sampleRate: 16000)   // 任意 chunk 大小，内部 FIFO/重采样
while vad.isReady(stream: stream) {
  vad.process(stream: stream)                               // 每次消费 1 个 512 样本窗口
  let speaking = vad.isSpeechDetected(stream: stream)       // 仅在 process 后更新
  while !vad.isEmpty(stream: stream) {
    let seg = vad.front(stream: stream)                     // SherpaOnnxSpeechSegmentWrapper: start(样本索引@16k), samples, n
    vad.pop(stream: stream)
    // seg.samples 即一段完整语音（16 kHz Float32）
  }
}
// 收尾/松手时：vad.flush(stream:) → 再 drain isReady/isEmpty；vad.reset(stream:) 复用
```

- 兼容 API（1.x 风格，有 deprecation 警告但最简单）：`vad.acceptWaveform(samples: chunk)` 内部自动跑 ready/process 循环，然后 `isSpeechDetected()/isEmpty()/front()/pop()/flush()/reset()`（无 `stream:` 参数）。
- 端点延迟 ≈ `minSilenceDuration`(0.8 s) + ≤1 窗口(32 ms) + 推理；长语音超过 `maxSpeechDuration` 会被强制切段，`buffer_size_in_seconds` 需 ≥ maxSpeechDuration + 余量。
- 与 CAM++/ASR 协作：`isSpeechDetected` 用于「开始说话/打断」判定，`front()` 出来的完整语音段送 CAM++ 计算 embedding 与 SpeechTranscriber 定稿（或流式 ASR 持续喂，VAD 只做端点）。

## 6. 后续可选（二阶段）

- VoxLock/TSE 二级声纹精校验：优先服务端 R5；端侧 VoxLock int8 74 MB 仅英文语料，中文需 POC。
- 不要引入 sherpa-onnx 之外的 ONNX Runtime 大依赖；`onnxruntime.framework` 由 sherpa-onnx SPM 自动带入（stub 嵌入 `Frameworks/` 正常）。
