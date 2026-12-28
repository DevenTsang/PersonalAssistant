# 富文本与聊天 UI（SwiftStreamingMarkdown + MermaidKit）

核验日期：2026-12-28。来源：两库官方仓库对应 tag 的 README/Package.swift/源码（SwiftStreamingMarkdown v0.7.0、MermaidKit v2.13.0）。状态：待集成（M1），下述 API 已核对源码，**集成后需真机验证**表格性能、Mermaid 覆盖与流式效果。

## 1. 选型与 SPM 接入

| 库 | URL / 版本 | 平台/tools | 产品/模块 | 依赖 |
|---|---|---|---|---|
| microsoft/SwiftStreamingMarkdown | `https://github.com/microsoft/SwiftStreamingMarkdown` `exactVersion: 0.7.0` | tools 5.9；iOS 16+ | product `SwiftStreamingMarkdown`，`import SwiftStreamingMarkdown` | `swift-markdown` 0.7.3、HighlightSwift（JSC 跑 highlight.js）、**iosMath**（不是 SwiftMath）、equatable、SwiftUI-Shimmer；体积约 +1 MB |
| 2389-research/MermaidKit | `https://github.com/2389-research/MermaidKit` `exactVersion: 2.13.0` | **tools 6.2**（需 Xcode 26，正好满足）、iOS 17+ | product `MermaidRender`（`import MermaidRender`）；需要解析/诊断时再加 `MermaidLayout` | 默认无依赖（LinuxRaster trait 才拉 Silica/Cairo，勿启用） |

`ios/project.yml` 追加（M1 再做；改动会让 SPM 缓存 key 失效）：

```yaml
packages:
  SwiftStreamingMarkdown:
    url: https://github.com/microsoft/SwiftStreamingMarkdown
    exactVersion: 0.7.0
  MermaidKit:
    url: https://github.com/2389-research/MermaidKit
    exactVersion: 2.13.0
# target dependencies:
#   - package: SwiftStreamingMarkdown
#     product: SwiftStreamingMarkdown
#   - package: MermaidKit
#     product: MermaidRender
```

注意：`CLAUDE.md` 技术栈里此前写的 SwiftMath 应更正为 iosMath（SwiftStreamingMarkdown 内部依赖）。

## 2. SwiftStreamingMarkdown 精确用法

- `MarkdownView(text: String, config: MarkdownRenderConfig = .default, listener: MarkdownListener? = nil)`：静态文本，`.task(id: text)` 解析。
- 流式：`StreamedMarkdownView(source: StreamedMarkdownSource, config: .default, listener: nil)`；协议只有 `var text: AsyncStream<String> { get }`，**每次 yield 必须是截至当前的完整 Markdown 快照（累积前缀）**，不是增量；视图每个快照全量重解析（非主线程解析），然后增量更新 UI。源对象示例：

```swift
final class TurnMarkdownSource: ObservableObject, StreamedMarkdownSource {
  let text: AsyncStream<String>
  private let continuation: AsyncStream<String>.Continuation
  private(set) var snapshot = ""
  init() {
    var cont: AsyncStream<String>.Continuation!
    text = AsyncStream { cont = $0 }
    continuation = cont
  }
  func append(_ delta: String) { snapshot += delta; continuation.yield(snapshot) }
  func finish() { continuation.finish() }
}
```

- `MarkdownListener`：6 个 async 方法**都没有默认实现，必须全实现**（`onRender(markdown:)`、`onTableCopyTap`、`onTableDownloadTap`、`onContextMenuAppear`、`onContextMenuTap`、`onImageTap`），另有可选 `resolveBundledResource(fileName:ext:)`。不需要回调时写空实现即可。
- `MarkdownRenderConfig`：`.default` 用 `withXxx(value:)` 组合；常用 `withShouldAnimateText(value:)`（逐词淡入 0.5 s）、`withCodeBlockConfig(value: CodeBlockConfig(theme: .github))`、`withBlockSpacing(value:)`。
  - **坑**：除 `withImageConfig` 外所有 builder 都会把 `imageConfig` 重置为 `.disabled`；用图片时最后再调 `.withImageConfig(...)`。
  - 无 `withCitationConfig` builder（直接构造 config 才能改）。
- 代码高亮：`CodeBlockConfig(theme:backgroundColor:foregroundColor:codeTextFonts:chromeTextFonts:)`；`Theme` 支持 `.default`、30 个 highlight.js 预设（`.github`/`.xcode` 等）、`.custom(lightCSS:darkCSS:)`。高亮通过共享 JSContext actor 串行执行，流式大代码块注意开销。
- **不支持自定义 fenced code block 渲染**：`CodeBlockView/BlockView` 均为 internal（`BlockView.swift` 硬编码 `case .codeBlock: CodeBlockView(...)`），唯一特例是 `blockmath` 映射 LaTeX。→ Mermaid 必须自己预处理分段（见第 4 节）。
- LaTeX：默认开启（无配置项）。行内 `\( ... \)`；块级 `$$ ... $$` / `\[ ... \]` 必须独占行（预处理成 ` ```blockmath ` → iosMath `MTMathUILabel`）。不支持的宏会被改写（`\dfrac`/`\tfrac`→`\frac`、`'`→`^\prime`、`\implies`→`\Rightarrow` 等）。
- 图片：默认禁用；启用需 `ImageConfig(enabled: true, allowedImageTypes: [.remote(allowedDomains: []), .assetCatalog, .bundledResource])`；仅 https、无自定义缓存，点击有全屏缩放；流式阶段图片可能闪烁。
- 无障碍：标题/列表/表格/代码按钮/图片有基础 label；字体是固定 `UIFont.systemFont(ofSize:)` **不跟随 Dynamic Type**，需要时在 `MarkdownRenderConfig` 里传自定义 `TextFonts`。
- 流式性能提示：块 ID 用语法树路径，未变化块可跳过比较；`StreamedMarkdownView` 内部未启用 `speculativeRewrite`，若流式中表格/强调符号不完整闪烁，可自行 `MarkdownParserImpl().parse(text:option: .init(speculativeRewrite: true, imageSupport: false))` + `RenderableDocument(document:config:)` + `DocumentView` 接管。

## 3. MermaidKit 精确用法

```swift
import SwiftUI
import MermaidRender
MermaidView(source, theme: nil, spacing: .compact)   // theme nil 跟随 colorScheme
```

- `MermaidView(_ source: String, theme: DiagramTheme? = nil, spacing: DiagramSpacing = .regular)`：同步在 body 渲染（NSCache 64 MB 缓存，冷渲染典型 ~15 ms、最差 ~25 ms），自然尺寸、只缩小不放大、超 4000 pt 自动缩放；无法解析时降级显示等宽源码，不崩；自带 VoiceOver label。
- `DiagramTheme(prefersDark:)` 或完整成员构造（`canvas` 需匹配宿主背景）；`DiagramSpacing`：`.regular/.compact/.comfortable` 或自定义（`textScale` 0.5…3）。
- 30 类图：flowchart/graph、sequence、class、ER、state、gantt、timeline、mindmap、journey、quadrant、pie、xychart-beta、kanban、radar-beta、gitGraph、sankey-beta、C4、architecture-beta、block-beta 等；忽略 `classDef/style/click/%%{init}%%` 等样式交互指令（不致命）；label 不支持 HTML 只有 `<br/>`；未知方言/超大输入返回 nil。
- 诊断与流式预览（v2.13，`import MermaidLayout`）：
  - `MermaidParser.analyzePreview(_ source:) -> PreviewAnalysis`（verdict `.complete/.prefix/.unsafe`，diagram/metadata/diagnostics/pending）；仅 flowchart 能从半截语法恢复 `.prefix`。
  - `MermaidRenderer.renderImage(diagram:theme:spacing:metadata:) async -> PlatformImage?` 用已解析 diagram 离屏渲染；用 ticket 防止旧快照覆盖新结果；`.unsafe` 时保留上一帧。
  - 终态诊断：`MermaidParser.diagnose(source, includeIgnoredStyling: false) -> [ParseDiagnostic]`（`.error` 不可绘 / `.note` 可绘但丢弃了部分语句）。
- 渲染失败降级：`MermaidView` 已显示源码；需要更醒目/点击全屏时，外层用 `MermaidParser.parse(src) == nil` 判断并显示代码块 + 诊断提示。

## 4. Mermaid 围栏分段方案（因 SwiftStreamingMarkdown 无自定义块钩子）

把 assistant 文本按**顶层** ```` ```mermaid ```` 围栏拆成段；围栏内的代码块状态机要识别开/闭与嵌套（只认行首 ``` 或 ```mermaid，忽略 `~~~` 内内容），流式未闭合的 mermaid 视为进行中（可用 `analyzePreview` 的 pending/verdict）。

```swift
enum RichSegment: Identifiable { case prose(String), mermaid(String) }
// 输入：整轮完整快照；输出：[RichSegment]
// LazyVStack(alignment: .leading, spacing: 12) {
//   prose   → MarkdownView(text:config:)（已完成段）或 StreamedMarkdownView（当前流式段）
//   mermaid → MermaidView(src, spacing: .regular)；流式中可先用 analyzePreview 判断 verdict
// }
```

- 流式：当前正在增长的文本段才用 `StreamedMarkdownView`，已完成的段用静态 `MarkdownView(text:)` 避免重复解析。
- 渲染顺序与自动滚动：`ScrollViewReader` + 底部 anchor，在新快照/新段落时 `scrollTo(..., anchor: .bottom)`；表格密集时限制刷新频率（如 50–100 ms 合并一次 yield）。
- A2UI 不在 MVP（D5）。

## 5. 语音聊天壳（自写 SwiftUI，约 200–300 行）

- 状态：`idle(待机唤醒)` / `listening(收音/VAD)` / `thinking(等 SSE)` / `speaking(播报)` / `interrupted`；`@Observable`（iOS 17+/26 可用）或 `ObservableObject` 统一驱动 UI 与音频。
- 气泡：用户文本（ASR final）+ assistant 富文本（分段渲染）；工具调用显示状态条（「正在查询…」），不播正文。
- 波形/电平：`TimelineView(.animation)` 读取环形缓冲的最近样本 RMS/幅度（由音频引擎 tap 更新，避免高频刷新整页）；录音时红点/「正在听」提示。
- 控制：唯一大按钮「打断/停止播报」（播报中）或状态提示；设计输入仅语音，无文字输入框；MVP 可保留调试日志入口。
- 性能：流式文本更新（SSE 高频）先合批，再驱动 Markdown 快照与自动滚动；只重绘当前 assistant 气泡。
