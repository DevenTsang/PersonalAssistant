# 构建 / CI / 发布（无 Mac，GitHub Actions + Sideloadly）

核验日期：2026-12-28。基于本仓库实测与 GitHub Actions 日志。

## 1. 链路总览

```
本地改代码 (Windows)
  → Gitea MCP 提交到 Gitea main（主仓）
  → GitHub Git Data API 单 commit 同步 DevenTsang/PersonalAssistant（镜像，经 127.0.0.1:7897 代理）
  → GitHub Actions ios-unsigned-ipa.yml (macos-15 + Xcode 26.3)
  → 下载 artifact → build/PersonalAssistant-M0.x.ipa
  → python -I scripts/validate_ipa.py <ipa>
  → Sideloadly (C:\Program Files\Sideloadly\sideloadly.exe) 用免费 Apple ID 签名安装到 iPhone（7 天需重签）
```

无 Mac 本地无法编译 iOS（Xcode/iOS SDK 仅 macOS）；xtool/xcross 有 SDK 许可与兼容风险，不采用。

## 2. 仓库同步规则

- **Gitea 是主仓**：用 Gitea MCP（`http://deventsang.dynv6.net:8070/mcp`，JSON-RPC tools/call）的 `create_or_update_file`，可一次传 `files` 数组（每个已有文件必须带 `sha`，用 `get_file_contents` 取）；删除文件用 `delete_file` 并带 `sha`。禁止 git 命令。
- **GitHub 镜像**：不要逐文件 PUT（会触发多次构建）。用 Git Data API 单 commit：
  1. `GET /repos/DevenTsang/PersonalAssistant/git/ref/heads/main` 取 base commit
  2. `GET /git/commits/{base}` 取 base tree
  3. 每个文件 `POST /git/blobs`（base64，`\r\n` 归一化为 `\n`）
  4. `POST /git/trees`（`base_tree` + 变更文件）
  5. `POST /git/commits`（message、tree、parents=[base]）
  6. `PATCH /git/refs/heads/main`（sha，force=false）
- PAT 存在用户全局 `C:\Users\20327\.claude\CLAUDE.md`（账号 `DevenTsang`），只放环境变量 `GH_TOKEN`，不入库。
- 所有 `https://api.github.com` 调用需 `--proxy http://127.0.0.1:7897`。
- 仅改文档/skill（不改 workflow/脚本/Swift）时，GitHub commit message 加 `[skip ci]` 跳过构建；改 workflow 或脚本必须跑一次验证。
- 提交信息末尾加 `Co-Authored-By: Claude Code <noreply@anthropic.com>`。

## 3. 工程与 workflow 要点（`.github/workflows/ios-unsigned-ipa.yml`）

当前关键配置（2026-12-28）：

| 项 | 值 | 说明 |
|---|---|---|
| runner | `macos-15` | `macos-26` 曾排队 >15 分钟被自动取消（runner 容量）；macos-15 分配快 |
| Xcode | `Select Xcode 26`：`ls -d /Applications/Xcode_26*.app \| sort -V \| tail -1` + `sudo xcode-select -s` | macos-15 默认 Xcode 16.4，缺 iOS 26 SpeechAnalyzer/`allowBluetoothHFP`；镜像内为 Xcode 26.3 |
| XcodeGen | `brew install xcodegen`（2.49.1） | 生成 `PersonalAssistant.xcodeproj` 与 `Support/Info.plist` |
| 模型缓存 | `actions/cache@v4` path `ios/PersonalAssistant/Models`，key `models-${{ hashFiles('scripts/fetch_models.sh') }}` | 缓存命中时 `fetch_models.sh` 幂等跳过下载 |
| SPM 缓存 | path `ios/SourcePackages`、`ios/build/DerivedData`、`~/Library/Caches/org.swift.swiftpm`，key `spm-${{ hashFiles('ios/project.yml') }}` | 改 project.yml（如升级 sherpa-onnx）自动失效 |
| 构建 | `xcodebuild build`，`-clonedSourcePackagesDirPath SourcePackages -derivedDataPath build/DerivedData`，`CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM=""` | **不要用 `archive`**：Xcode 26.3 archive 校验报 `Archive Missing Bundle Identifier`（Xcode 26.6 上 archive 曾成功；build 方式各版本通用） |
| 打包 | `cp -R build/DerivedData/Build/Products/Release-iphoneos/PersonalAssistant.app build/Payload/` + `zip -qry PersonalAssistant-unsigned.ipa Payload` | 产物路径 `ios/build/PersonalAssistant-unsigned.ipa` |
| 校验 | `python3 ../scripts/validate_ipa.py build/PersonalAssistant-unsigned.ipa` | 在 Upload 前拦截坏包；已在 run 52216711361（2026-12-28，热缓存 1m16s）实测通过 |
| Artifact | `PersonalAssistant-unsigned-ipa`（`actions/upload-artifact@v4`，`if-no-files-found: error`） | 必须下载后先本地校验 |

实测耗时：冷构建（下载模型 35 MB + 拉取 SPM + 全量编译）2 分 33 秒；热构建（缓存全命中）1 分 11 秒（缓存恢复 13s + 编译 32s）。

## 4. `ios/project.yml` 约定

- `packages.sherpaOnnx`: `url: https://github.com/k2-fsa/sherpa-onnx`, `exactVersion: 2.0.4`；target dependency `package: sherpaOnnx, product: sherpa-onnx`（静态 xcframework，自动嵌入两个 stub `Frameworks/{SherpaOnnxC,onnxruntime}.framework`，正常）。
- **资源目录必须用 folder reference**：`sources: - path: PersonalAssistant/Models, type: folder, buildPhase: resources`，且 Swift 源列表 `excludes: [Models]`。文件夹名**不能**是 `Resources`（见下）。
- `info.properties` 显式写 `CFBundleIdentifier: $(PRODUCT_BUNDLE_IDENTIFIER)`，以及 `NSMicrophoneUsageDescription`、`NSSpeechRecognitionUsageDescription`、`UILaunchScreen: {}`、`ITSAppUsesNonExemptEncryption: false`、`TARGETED_DEVICE_FAMILY: 1`、iOS 26.0。

### 为什么不能用 `.app/Resources/`
Apple 平台禁止 app bundle 根目录出现 `Resources/`（dotnet/macios PR #20593 专门加构建期检查）。真机上 iOS 安装器（IXPlaceholder）读取 bundle 时报：
`APIInternalError ... IXErrorDomain Code=13 "Failed to get bundle ID from .../Payload/PersonalAssistant.app" ... NSLocalizedFailureReason=Missing bundle ID`，即使 `Info.plist` 的 `CFBundleIdentifier` 完全正确。改名 `Models/` 后安装成功。新增任何顶层资源目录都避开 `Resources`。

## 5. 模型获取（`scripts/fetch_models.sh`）

- 输出到 `ios/PersonalAssistant/Models/{kws,campplus,vad}`（gitignore：`ios/PersonalAssistant/Models/`）。
- KWS：`https://github.com/k2-fsa/sherpa-onnx/releases/download/kws-models/sherpa-onnx-kws-zipformer-zh-en-3M-2025-12-20.tar.bz2`，取 `encoder-epoch-13-avg-2-chunk-16-left-64.int8.onnx`、`decoder-...onnx`、`joiner-...int8.onnx`、`tokens.txt` 并改名 `encoder.int8.onnx` / `decoder.onnx` / `joiner.int8.onnx`；写入 `keywords.txt` 一行：`n ǐ h ǎo x iǎo zh ù sh ǒu @你好小助手`。
- CAM++：`https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx`，28,281,165 bytes，SHA-256 `53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b`（第三方文档给的值不对，以实际下载为准）。
- 幂等：KWS 5 个文件齐全跳过；CAM++ / Silero VAD 存在且 sha256 校验通过跳过（兼容 `sha256sum` / `shasum -a 256`）。
- Silero VAD（M0.3）：`https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx`，643,854 B，SHA-256 `9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6`（实测核验）。
- 新增模型：同步改 `fetch_models.sh`、workflow 缓存 path（若换目录）、`validate_ipa.py` 的必需文件列表。

## 6. 取回并校验 artifact

```bash
export GH_TOKEN=<从全局 CLAUDE.md 读取>
api=https://api.github.com/repos/DevenTsang/PersonalAssistant/actions/runs/<run_id>
# 1) 查状态/步骤
curl -s --proxy http://127.0.0.1:7897 "$api/jobs" -H "Authorization: token $GH_TOKEN" -H "Accept: application/vnd.github+json"
# 2) 取 artifact id 后下载（必须 -L 跟随 302 并带 Authorization）
curl -sL --proxy http://127.0.0.1:7897 "$api/artifacts/<artifact_id>/zip" -H "Authorization: token $GH_TOKEN" -o artifact.zip
unzip -o artifact.zip   # 得到 PersonalAssistant-unsigned.ipa
cp PersonalAssistant-unsigned.ipa build/PersonalAssistant-M0.x.ipa
python -I scripts/validate_ipa.py build/PersonalAssistant-M0.x.ipa
```

`scripts/validate_ipa.py` 检查：zip 完整、唯一 `Payload/*.app`、无 `__MACOSX`、根目录无 `Resources/`、`Info.plist` 可读且 `CFBundleIdentifier`/`CFBundleExecutable`/`MinimumOSVersion`/版本号有效、可执行文件存在且为 arm64 Mach-O、`Models/kws` 5 文件、`Models/campplus` 与 `Models/vad/silero_vad.onnx` 模型齐全。选项：`--skip-models`、`--no-kws`。

失败日志：`curl -sL --proxy ... "$api/logs"` 返回 zip；同时直接抓 job log 更简单：`/actions/jobs/<job_id>/logs`。先搜 `error:` / `##\[error\]`。

## 7. CI 失败/排队处理

| 现象 | 处理 |
|---|---|
| job `cancelled`、`runner_name` 为空、无日志，约 15 分钟 | macOS runner 容量排队超时，非代码问题；等 1–2 分钟后 `POST .../actions/workflows/ios-unsigned-ipa.yml/dispatches` `{"ref":"main"}`，只保留一个运行中的任务 |
| 推送导致多个 run | 取消旧的（`POST /actions/runs/<id>/cancel`），只等最新的 |
| `Select Xcode 26` 失败 | 看 `ls -d /Applications/Xcode_26*.app`；镜像升级后路径可能变化 |
| 编译错误 | 必看第一条 error；修复后合并诊断再推；同一技术路径失败 3 次停下查官方文档/版本 |
| archive 相关错误 | 确认 workflow 用的是 `build` 不是 `archive` |

## 8. 安装（Sideloadly）

- 程序：`C:\Program Files\Sideloadly\sideloadly.exe`（0.80，桌面/开始菜单快捷方式）。免费 Apple ID 签名 7 天有效；iPhone 已开开发者模式。
- 手机端 Keycloak 登录失败多为输入法全角/空格/自动填充，用英文键盘手输、关自动填充。
- 安装报 `IXErrorDomain Code=13 Missing bundle ID` 先确认不是 `.app/Resources/`；若为旧安装残留，先在手机删除旧「PA 探针」再装。
- 每次重新打包后覆盖 `build/PersonalAssistant-M0.x.ipa`（文件名带版本号，避免 Sideloadly 选到旧包）。
- 装完标题应与版本一致（如「PA 探针 M0.2」）；日志在 App 内，截图放到 `D:\PersonalAssistant\` 根目录供读取。
