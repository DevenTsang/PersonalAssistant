# 平台接入：Keycloak SSO、会话 API、/run_sse

核验日期：2026-12-28（M0.1 真机 + PC 模拟实测）。

## 1. 地址与身份

- 平台（经反代）：`https://deventsang.dynv6.net:7902`（Let's Encrypt 通配证书，证书 2027-03-23 到期，**仅 IPv6**；无 IPv6 网络不可达）。
- Keycloak：`https://deventsang.dynv6.net:8443/realms/mate`；账号示例 `user@mate.local`；`user_id` = Keycloak 用户邮箱。
- 鉴权方式：
  - **App 用 Keycloak SSO session cookie**：`GET /login` → Keycloak 登录 → `/auth/callback/keycloak` → `/dashboard`，拿到域名 `deventsang.dynv6.net` 的 `session` cookie；调平台接口带 `Cookie: session=...`。
  - Basic / `POST /auth/token` 只匹配服务端内置 `AUTH_USERNAME/AUTH_PASSWORD` 管理员账号（admin/security/credentials.py），**权限过大，App 不用**。
  - 正式版需服务端支持 Keycloak access token / OIDC PKCE（R1 扩展，见 `probe-and-tracking.md`）。
- 手机端 Keycloak 报 `Invalid username or password` 而 PC 正常：输入法全角/首尾空格/自动填充/微信键盘，换英文键盘手输、关闭自动填充、用无痕方式验证。

## 2. WKWebView 登录与 cookie 捕获（已验证）

源码：`ios/PersonalAssistant/SessionAuth.swift`。要点：

```swift
let web = WKWebView(frame: .zero, configuration: { let c = WKWebViewConfiguration(); c.websiteDataStore = .default(); return c }())
web.load(URLRequest(url: URL(string: "https://deventsang.dynv6.net:7902/login")!))
// WKNavigationDelegate.didFinish: path 以 /dashboard 或 /copilot 开头 → 触发捕获
WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
  let header = cookies.filter { $0.domain.contains("deventsang.dynv6.net") }
    .map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
  // 调平台时设置 req.setValue(header, forHTTPHeaderField: "Cookie")
}
```

- 当前探针把 cookie header 存 `UserDefaults`（键 `mate_session_cookie`）；**生产版应迁到 Keychain**（见第 5 节），多域名合并用 `WKHTTPCookieStore` / `HTTPCookieStorage` 中 `deventsang.dynv6.net` 域 cookie。
- 401 时清 cookie 并重新弹登录页；cookie 过期时间以服务端为准。

## 3. 会话 API（经 7902）

| 操作 | 请求 | 响应（实测） |
|---|---|---|
| 创建会话 | `POST /apps/Personal_Assistant/users/{user_id}/sessions`，header `Cookie` + `Content-Type: application/json`，body `{}` | 200，`{"id":"<uuid>", ...}`；`user_id` 需 URL 编码（邮箱里的 `@` 可用 `addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)`） |
| 会话列表 | `GET /apps/Personal_Assistant/users/{user_id}/sessions` | 200，`[]`（空列表）；历史消息接口/结构**待实测**（R4） |

- 必须先创建会话拿 `id`；`GET` 列表返回的会话对象字段、消息历史的读取/恢复/删除接口待后续与服务端确认（R4）。

## 4. `/run_sse`

请求（实测可用，2026-12-28）：

```http
POST https://deventsang.dynv6.net:7902/run_sse
Content-Type: application/json
Accept: text/event-stream
Cookie: session=...

{
  "app_name": "Personal_Assistant",
  "user_id": "user@mate.local",
  "sessionId": "<uuid，必须非空，camelCase>",
  "new_message": { "role": "user", "parts": [ { "text": "<ASR final>" } ] },
  "streaming": true
}
```

- `sessionId` 用 **camelCase**、不能为 null/空（否则 422 / 404 `Session not found`）；历史归档里的 `session_id: null` 协议已作废。
- 解析：`URLSession.shared.bytes(for: req)`，逐行 `for try await line in bytes.lines`，只处理 `line.hasPrefix("data:")`；payload 为空或 `[DONE]` 跳过；`try? JSONSerialization` 解析，单行坏事件跳过不中断。
- 每个事件字段（ADK 格式）：
  - `session_id`（snake_case，可回填校验）、`author`、`partial`、`content.parts[].text`、`content.parts[].thought`
  - **必须过滤 `thought == true` 的 part**：模型思考过程会混在 `content.parts` 中（英文推理），不能进正文/TTS。
  - `author == "user"` 回显忽略。
  - `functionCall` / `functionResponse` → 工具状态提示（「正在查询…」），不播文本、不进正文。
  - `partial == true`：流式增量事件（实测 1 轮 113–207 个）；`partial == false` 且 author 为 agent：本轮最终文本（实测 FINAL 纯中文）。**partial 文本是增量还是累计快照未判定**：UI 临时展示按实测验证后再定（默认策略：仅拼接非 thought part，FINAL 到达时以 FINAL 覆盖；若 FINAL 只是最后一段则改为累积）。→ 真机/联调必验。
- 事件映射（设计）：partial → 屏幕流式渲染；final → 定稿文本 + 切句（首句 ≤15 字）入 TTS；工具调用/结果 → 状态提示；流结束/超时 → `turn.end`。
- 超时与取消（设计值）：首字 8 s 提示「稍等」；整轮 90 s；SSE 空闲 30 s 判超时（`URLRequest.timeoutInterval` 只能覆盖请求/资源间隔，需自建 watchdog 计时器，每收到事件重置）。用户打断/新唤醒时取消 `Task` 并关闭 SSE、`AVSpeechSynthesizer.stopSpeaking(at: .immediate)`、停止播放节点；打断后 0.5 s 内不重触发唤醒。
- 实测耗时：首字 partial 1.6–1.8 s，FINAL 2.5–2.9 s，整体 2.7–3.0 s（iPhone 12 IPv6 真机）。

## 5. Keychain 存取（生产版 cookie 存储，API 已核验）

```swift
import Security

func saveCookie(_ value: String, service: String = "com.deven.personalassistant.session", account: String = "session") throws {
    let data = Data(value.utf8)
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service, kSecAttrAccount as String: account]
    SecItemDelete(query as CFDictionary)
    var add = query
    add[kSecValueData as String] = data
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(add as CFDictionary, nil)
    guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
}

func loadCookie(service: String = "com.deven.personalassistant.session", account: String = "session") -> String? {
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service, kSecAttrAccount as String: account,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
    return String(data: data, encoding: .utf8)
}
```

- 先 `SecItemDelete` 再 `SecItemAdd` 实现 upsert；`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` 不随备份迁移且解锁后可用。
- 权限：首次读取 cookie 需已解锁；Keychain 无需额外 entitlement（单 App 本机使用）。

来源：平台接口实测（Issue #1 评论）、`SSEProbe.swift`、`SessionAuth.swift`、Apple Security 文档（`SecItemAdd`/`SecItemCopyMatching`/`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）。
