# PersonalAssistant

个人语音助手 iOS App（端侧）— 代码仓库。项目文档（设计、调研、归档等）统一放在 [Gitea Wiki](http://deventsang.dynv6.net:8069/deven/PersonalAssistant/wiki)。

- [CLAUDE.md](CLAUDE.md) — 实现信息、已确认决策、技术栈、规矩（新机器先看这个）
- [项目级开发 Skill](.claude/skills/personal-assistant-dev/SKILL.md) — 组件用法、构建/发布/探针规范（开发前先读）

## M0 真机探针原型

- 工程：`ios/`（XcodeGen 生成 Xcode 工程，iOS 26.0，SwiftUI，SPM 依赖 sherpa-onnx 2.0.4）
- CI：`.github/workflows/ios-unsigned-ipa.yml` — GitHub Actions `macos-15` + Xcode 26.3 构建未签名 ipa（缓存模型/SPM/DerivedData，打包后自动校验），artifact：`PersonalAssistant-unsigned-ipa`
- 模型：`scripts/fetch_models.sh` 下载 KWS 与 CAM++，打入 `PersonalAssistant.app/Models/`（禁止 `Resources/` 根目录）
- Windows 安装：Sideloadly + 免费 Apple ID（7 天重签）
- 任务跟踪：Gitea Issue #1

### 本地构建（仅 Mac，可选）

```bash
cd ios
xcodegen generate
open PersonalAssistant.xcodeproj
```
