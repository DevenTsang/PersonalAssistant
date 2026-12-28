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

## 3. 会话 API（经 7902；2026-12-28 用 Keycloak session cookie 实测）

| 操作 | 请求 | 响应（实测） |
|---|---|---|
| 创建会话 | `POST /apps/Personal_Assistant/users/{user_id}/sessions`，`Cookie` + `Content-Type: application/json`，body `{}` | 200：`{"id":"<uuid>","appName":"Personal_Assistant","userId":"user@mate.local","state":{...},"events":[],"lastUpdateTime":1798427719.057}`；`user_id` URL 编码（`addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)`） |
| 会话列表 | `GET .../users/{user_id}/sessions` | 200：会话对象数组（`id/appName/userId/state/events/lastUpdateTime`）；**摘要列表中 `events` 为空数组**（即使会话有历史），`state` 含 `_mate_project`、`_ag_ui_user_id/_app_name/_thread_id`、`all_token_usage` 等 |
| 会话详情/历史 | `GET .../users/{user_id}/sessions/{session_id}` | 200：同上结构，**`events` 为完整历史**（含 user 回显、thought、functionCall/functionResponse、text）；7 轮对话约 15 条 event |
| 删除会话 | `DELETE .../users/{user_id}/sessions/{session_id}` | 200 body `null`；再 GET 返回 404 `{"detail":"Session not found"}` |

- `GET sessions` 的 `user_id` 路径需编码；ADK 标准语义（由平台代理透传）：`POST` body 也可带 `state`/`session_id`（未用，按 `{}` 即可）。
- 历史回放：遍历 `events[]`，按 `author`（`user` / `Personal_Assistant`）、`content.parts` 类型过滤：`thought==true` 不显示、`functionCall/functionResponse` 不显示为正文、`user` 文本作为用户气泡；最终回答取 agent 的非 thought text。`partial` 字段在历史中缺省或 false。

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
- 每个事件字段（ADK 格式，PC 端抓包实测 2026-12-28）：
  - 顶层键：`author`、`partial`、`content`、`finishReason`（final 为 `STOP`）、`id`、`invocationId`、`timestamp`、`actions`（含 `stateDelta/artifactDelta/endOfAgent` 等）、`modelVersion`、`nodeInfo`、`usageMetadata`、`longRunningToolIds`、`customMetadata`（工具结果事件）；没有 `turnComplete` 字段，**流关闭即本轮结束**；`session_id` 字段不是每个事件都有。
  - `content.parts[]` 类型：`text`、`thought:true` 的文本、`functionCall`、`functionResponse`。
  - **必须过滤 `thought == true` 的 part**：模型思考过程混在 `content.parts`（英文推理），不能进正文/TTS。**final 事件也可能是 `[thought, functionCall]` 且无正文 text**（工具调用步骤），不能当回答内容。
  - `author == "user"` 回显忽略。
  - **partial 语义（已确认）**：`partial == true` 的文本是**增量 delta**（如「杭州」「是」「浙江省」「省会」…），顺序拼接 == 同一模型步的 FINAL 全文；多句中文场景 94 个 partial 拼接与 FINAL 完全一致。UI：`revealed += text`；收到 `partial == false` 的同段文本时以 FINAL 全文覆盖确认。
  - **工具调用/结果在 parts 里，不在顶层字段**（顶层 `functionCall` 兼容判断保留但不可依赖）：
    - 流式 partial 事件里 `parts[].functionCall` 带 `id`、`name`、`partialArgs`（如 `[{"jsonPath":"$.query","stringValue":"杭州","willContinue":true}]`）、`willContinue`；
    - 完整调用见 final/history：`{"functionCall":{"id":"call_...","name":"mcp_common_searxng_search","args":{...}}}`；结果：`{"functionResponse":{"id":"call_...","name":"...","response":{"content":[{"text":"<JSON字符串>"}],"isError":false}}}`；
    - 工具循环一轮可能有多次 final（thought+functionCall → functionResponse → … → 最后一个带正文的 final；实测带搜索的问题事件数 923、partial 217，首字 26.6 s，远超无工具问答）。工具调用期间只显示状态提示（「正在查询…」），不播报、不进正文。
  - 多轮/工具场景下最终回答 = **最后一个含非 thought 正文的 final text**；中间步只有 thought/functionCall。
- 事件映射（定稿）：
  - `partial == true` 非 thought text → `revealed += text` 屏幕流式；
  - `partial == false` 非 thought text（author=agent）→ 以该 final 文本覆盖本步 `revealed`、记为 `finalText`（若后续又有新 partial，说明进入下一模型步，`revealed` 重置）；切句入 TTS 用 `finalText`（仅正文 final，跳过 thought/functionCall）；
  - `functionCall/functionResponse` → 状态提示；流结束/超时/取消 → `turn.end`。
- 超时与取消（设计值）：首字 8 s 提示「稍等」；整轮 90 s；SSE 空闲 30 s 判超时（`URLRequest.timeoutInterval` 只能覆盖请求/资源间隔，需自建 watchdog 计时器，每收到事件重置；实现见 `voice-pipeline-integration.md` §7）。用户打断/新唤醒时取消 `Task` 并关闭 SSE、`AVSpeechSynthesizer.stopSpeaking(at: .immediate)`、停止播放节点；打断后 0.5 s 内不重触发唤醒。
- 实测耗时：无工具问答首字 partial 1.6–1.8 s，FINAL 2.5–2.9 s，整体 2.7–3.0 s（iPhone 12 IPv6 真机）；PC 多句问答首字 ~8.7 s/FINAL 9.2 s；带搜索工具（天气）首字 26.6 s/FINAL 26.7 s、923 事件 → 工具调用期间必须给状态提示，超时 90 s 足够但 8 s 首字提示很有必要。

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
