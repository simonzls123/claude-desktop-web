# Claude Desktop 手机控制桥（claude-desktop-web）

在手机上查看并继续 **Claude Desktop（Code 标签页）** 里正在进行的会话——真正驱动桌面端同一个窗口，而不是另开一个 CLI 新会话。

包含三部分：

- **桥**（`bridge.py` + `uia_helper.ps1`）：跑在 Windows 电脑上的 HTTP 服务（默认 8787），读取会话 JSONL + 通过 Windows UI Automation 驱动桌面端。
- **手机网页 PWA**（`web/`）：单文件 SPA，浏览器打开即用，可安装到桌面。
- **鸿蒙原生 App**（`harmony-client/`，ArkTS/ArkUI）：会话树、聊天、发图、审批按钮、内置 ArkWeb 调试页；**本地通知**（任务完成 / 需要审批时提醒，点击通知直达对应会话）与**桌面服务卡片**（显示进行中任务数/最近会话，卡片内可刷新，点击直达会话）；浅色图标（奶油底 + 橙色对话气泡）。
- **通知快捷审批 / 分享即发送 / 实况窗（鸿蒙 App）**：审批通知直接带「Allow / Deny」操作按钮，点一下后台调桥 `/api/click` 完成审批并打开该会话；其他 App 分享文字/图片/文件到「Claude 桌面」→ 弹出会话选择器 → 选会话直接发送；实况窗（华为 Live View Kit）在有会话进行中时显示状态栏胶囊/锁屏卡片（代码已实现并通过参数校验，实际展示需在华为开发者联盟为该应用申请「实况窗权益」，未开通时自动降级不报错）；发送成功后自动收起软键盘。
- **稳定性与体验（鸿蒙 App）**：回前台/网络切换立即重建 SSE 并补齐消息，SSE 心跳看门狗（>30s 无数据自动断线重连，桥每 10s 心跳）；GET 自动重试一次、发送读超时 180s、错误按类型提示；设置页「连接诊断」（推送在线/轮询、最近同步、最近事件，可长按复制）；按会话保存草稿、多行输入、列表下拉刷新、折叠状态持久化、消息长按复制、图片点击全屏预览、附件点击打开、推送断开时聊天页顶部提示轮询兜底。
- **公网中转模板**（`relay/`）：可选，把桥经阿里云反向隧道 + nginx HTTPS 暴露，配合两层验证在任意网络下访问。

> 仓库内所有域名、IP、访问码、长密钥、SSH 私钥、签名配置均为占位符或未入库，部署时请自行替换/生成（见下文“配置与凭据”）。

---

## 功能特性

- **会话列表**：按桌面侧栏还原的分组 / 工作区 / 嵌套子会话层级；搜索；「进行中 / 默认」筛选（App 默认选中「进行中」）；刚完成的任务标记「刚完成」（24 小时内）。
- **聊天**：Markdown 渲染（标题、列表、表格、代码块、链接可点）、Claude 发来的图片/文件、用户发送的图片、停止按钮、审批按钮（Allow / Deny）。
- **thinking 过程块**：同一 assistant 回合的多个 thinking 合并为一条可折叠「思考过程」块（弱化灰字，默认折叠时单行预览**最新**思考内容末尾（按显示宽度自适应一屏，半角/全角计宽），点击展开全文、默认跟随到底部看最新，可长按复制/滚动；超长截断保留首尾，单块 ≤ 约 3k 字）；旧会话（无 thinking）不受影响。
- **实时推送（SSE）**：`GET /api/events` 长连接推送指定会话的 transcript 增量与会话列表/状态变化（实测文件落盘到手机显示约 0.1~1s）；事件带 `id`/`seq`/`start`/`total` 偏移，断线自动重连后回退到 `/api/transcript?after=` 补齐；推送不可用时自动降级回原有轮询（聊天 900ms、列表 5s），另保留低频安全兜底。
- **发送与控制**：发送文本、图片（相册选图 → 压缩 → 粘贴进输入框）或**任意文件附件**（最多 6 个、单个 ≤ 20MB、总大小约 ≤ 30MB：桥把附件落到本机临时目录，再经桌面输入框「+」菜单 →「Add files or photos」挂成真正的附件，和手动选择文件效果一致）、停止生成、按工作区新建会话（可带首句）、桌面端打开指定会话。
- **两层验证**：访问码（`token`）+ 长密钥（`key`）必须同时正确（请求头 `X-Token`/`X-Key` 或查询参数 `?t=&k=`），每 IP 认证失败限速。
- **调试网页转发 `/web/<端口>/`**：手机直接打开电脑上跑着的开发服务器页面（Vite 等，任意 1024–65535 端口），页面里的同源 `/api/...`、`localhost:<其它端口>` 调用、WebSocket(HMR) 一并转发；App 内置 ArkWeb 调试页用文档启动脚本改写页面请求；聊天里出现 `http://localhost:<端口>/...` 可直接点击打开。
- **离线/自启**：桥与中继隧道可开机自启（启动文件夹 VBS + `wscript` 隐藏运行），日志写入 `bridge.log` / `relay/relay.log`。

---

## 架构

```
┌──────────────────┐     ┌──────────────────┐
│ 鸿蒙 App (ArkUI) │     │ 手机浏览器 PWA   │
│ harmony-client/  │     │ web/index.html   │
└────────┬─────────┘     └────────┬─────────┘
         │  HTTP(S)  X-Token/X-Key 或 ?t=&k=
         ▼
┌─────────────────────────────────────────────────────────────┐
│ 家里电脑  bridge.py  (0.0.0.0:8787，可 CDW_PORT 改端口)       │
│  · 读：tail ~/.claude/projects/<enc-cwd>/<cliSessionId>.jsonl │
│  · 写：uia_helper.ps1（PowerShell + Windows UI Automation）  │
│  · 本地调试网页转发 /web/<端口>/ → 127.0.0.1:<端口>           │
└───────────┬───────────────────────────┬─────────────────────┘
            │ stdin/stdout JSON 行协议   │ 可选：ssh -R 反向隧道
            ▼                           ▼
   Claude Desktop (Code tab)   阿里云服务器 nginx :8444 (HTTPS)
   真实窗口 / 侧栏 / 输入框      → 127.0.0.1:8787（仅回环）
```

- **读侧**：桥直接 tail 桌面端当前会话的 JSONL（`~/.claude/projects/<编码后的 cwd>/<cliSessionId>.jsonl`），本地会话 ID（`local_<uuid>`）到 `cliSessionId` 的映射在
  `%LOCALAPPDATA%\Claude-3p\claude-code-sessions\<账号>\<工作区>\local_*.json`；运行状态在 `~/.claude/sessions/<pid>.json`。
  会话 JSONL 很大（可达数百 MB），桥用字节偏移缓存做**增量解析**，轮询/推送只读新增部分。缓存按字符预算 LRU 淘汰；首屏只下发最近 60 条（`before=` 可向上加载更早）；同一回合的多个 thinking 合并为一条并截断，避免条目/缓存膨胀。
- **推送侧**：后台 watcher 线程约 0.15s 轮询被订阅会话的 JSONL 大小与解析脏区（含原地更新），约 0.6s 检查会话存储/状态文件指纹；有变化即向 SSE 订阅者广播 `transcript` / `sessions` 事件。同一回合的 thinking 合并块增长属于「原地更新」，事件会带上最早变化的条目下标并重发尾部切片。
- **写侧**：不另起 CLI，而是通过 UIA 操作已打开的桌面窗口：侧栏条目点击/深链接打开会话 → 聚焦输入框（ProseMirror，名称 "Prompt"）→ 剪贴板粘贴 → 回车；停止 = 点击 "Stop"；审批 = 点击 Allow/Deny 按钮。
  桌面被锁屏/失焦时，纯文字发送走 `ValuePattern.SetValue` + `Invoke` 的 UIA 兜底（图片粘贴需要解锁）。
- 桌面端存在多个 `RootWebArea` 文档（外层壳 + 内层 `app://localhost/epitaxy/...`），`uia_helper.ps1` 的 `Get-Root` 会按名称/URL 过滤到内层文档。

---

## 目录结构

```
claude-desktop-web/
├── bridge.py                 # 桥主程序（Python 标准库，无第三方依赖）
├── uia_helper.ps1            # PowerShell UIA 助手（UTF-8 with BOM；常驻子进程，JSON 行协议）
├── start.bat / run-hidden.vbs / install-autostart.ps1 / uninstall-autostart.ps1
├── allow-firewall.ps1        # 放行 Windows 防火墙 8787（需管理员）
├── tailscale-https.ps1/.bat  # 可选：用 Tailscale Serve 暴露 HTTPS
├── state.example.json        # state.json 格式示例（真实文件不入库）
├── web/                      # 手机网页 PWA
│   ├── index.html            # 单文件 SPA（两层验证、会话树、聊天、Markdown、图片、发图、审批、PWA）
│   ├── sw.js / manifest.webmanifest 由桥内置输出
│   └── icon-192.png / icon-512.png
├── relay/                    # 可选：公网 HTTPS 中转（详见 relay/README.md）
│   ├── supervisor.py         # ssh -R 反向隧道守护（读取 config.json，自动重连）
│   ├── config.example.json   # → 复制为 config.json 填服务器地址等
│   ├── run-relay.vbs / install-autostart.ps1 / uninstall-autostart.ps1
│   ├── nginx-claude-relay.conf / nginx-websocket-map.conf
│   ├── sshd-60-claude-relay.conf
│   └── README.md             # 中转部署、安全与运维手册
└── harmony-client/           # 鸿蒙原生客户端（HarmonyOS 5+/7，ArkTS）
    ├── entry/src/main/ets/
    │   ├── pages/Index.ets            # 设置 / 列表 / 聊天 / 调试网页 四态切换（列表 SSE 推送）
    │   ├── components/SessionList.ets # 会话树、搜索、进行中/默认筛选（默认进行中）
    │   ├── components/ChatView.ets    # 聊天页（SSE 推送+轮询兜底、列表懒加载、Markdown、图片、发图、停止、审批、可点链接）
    │   ├── components/ThinkBlock.ets  # 合并「思考过程」折叠块（尾部预览、展开跟随底部、长按复制）
    │   ├── components/DevWebView.ets  # 内置 ArkWeb 调试页 + 文档启动脚本改写请求
    │   ├── model/Api.ets / Models.ets # HTTP 封装与数据类型
    │   ├── model/Push.ets             # SSE 客户端（http.requestInStream 流式解析）
    │   └── util/Md.ets / Fmt.ets / Theme.ets
    ├── build.bat / README.md          # 命令行构建与安装说明
    └── AppScope / entry/src/main/module.json5 ...
```

---

## 快速开始（局域网直连）

**环境**：Windows 10/11 x64、Python 3.10+（开发用 3.14，`start.bat` 优先 `py -3.14`，否则回退 `python`）、PowerShell 5.1、已登录的 Claude Desktop（Code 标签页）。

1. **配置凭据**：首次启动时若没有 `state.json`，桥会自动生成随机的 6 位访问码与 32 位长密钥并写入 `state.json`；也可以复制 `state.example.json` 为 `state.json` 自行设定 `token` / `key`。
2. **启动桥**：
   ```powershell
   py -3.14 -u bridge.py
   ```
   或双击 `start.bat`。启动后控制台会打印带凭据的手机访问地址：
   `http://<电脑IP>:8787/?t=<访问码>&k=<长密钥>`，日志同时写入 `bridge.log`。
   可用环境变量 `CDW_PORT` 改监听端口（默认 `8787`）。
3. **防火墙**（管理员 PowerShell 运行一次）：
   ```powershell
   powershell -ExecutionPolicy Bypass -File allow-firewall.ps1
   ```
4. **手机访问**：手机与电脑同一局域网，浏览器打开上面的地址即可；打开后凭据会存入 localStorage，之后直接访问 `http://<电脑IP>:8787/` 也能进。
   想要 PWA（主屏幕图标 / Service Worker / 系统通知）需要 HTTPS：可参考 `relay/`（公网 HTTPS）或 `tailscale-https.ps1`。
5. **开机自启**（可选）：`install-autostart.ps1` 在启动文件夹创建 `ClaudeDesktopWebBridge.vbs`（隐藏窗口运行 `run-hidden.vbs`）；卸载用 `uninstall-autostart.ps1`。

### 配置与凭据（不入库）

| 文件 | 作用 | 说明 |
|---|---|---|
| `state.json` | 访问码 `token` + 长密钥 `key` | 自动生成或手动创建；**切勿提交** |
| `relay/config.json` | 中转服务器 `host` / 用户 / 密钥文件名 | 由 `relay/config.example.json` 复制 |
| `relay/relay_key`、`known_hosts` | 隧道专用 SSH 私钥与主机指纹 | 自行 `ssh-keygen` 生成 |
| `harmony-client/.sign/` | DevEco 自动签名的本地配置 | 含本机路径与密码，不入库 |

以上文件均已写入 `.gitignore`。

---

## 认证与安全

- **两层验证**：除 `/`、`/sw.js`、`/manifest.webmanifest`、图标和 `/api/ping` 外，所有 `/api/*`、`/web/*` 请求都要求同时具备：
  - 请求头 `X-Token: <token>` 与 `X-Key: <key>`，或
  - 查询参数 `?t=<token>&k=<key>`（图片、WebView、SSE 推送 `/api/events`、WebSocket 升级等无法带自定义头的场景使用）。
  用 `hmac.compare_digest` 比较，避免时序侧信道。
- **推送限流保护**：`/api/events` 与其它 `/api/*` 共用同一套每 IP 失败限速；另外限制并发订阅数（单 IP 最多 8 个、全局 64 个，超限返回 429/503）；`/api/events` 的访问日志不记录查询串（避免 t/k 落盘）。
- **失败限速**：同一 IP 5 分钟内失败 10 次 → 返回 429 并锁定 15 分钟；当对端是 127.0.0.1（nginx 反代）时以 `X-Real-IP` 识别真实来源。
- **调试页 cookie**：`/web/<端口>/?t=&k=` 通过后下发 HttpOnly cookie `cdw_wa`（授权）与 `cdw_dev=<端口>.<签名>`（目标端口，签名密钥由 `token|key` 派生，改 key 后旧 cookie 自动失效）。页面后续的绝对路径资源、`/api/...` 与 WebSocket 凭 cookie 路由到该 dev 端口（不带桥凭据时）。
- **公网暴露注意**：公网 URL 含凭据，不要发到公开场合；nginx 侧关闭 access_log、加 `noindex`/`no-referrer`/`no-store`；泄露后改 `state.json` 并重启桥即可令旧链接与旧 cookie 失效。详见 [`relay/README.md`](relay/README.md)。

---

## HTTP 接口参考

所有 JSON 响应；除特别标注外都需要两层验证。`/api/send`、`/api/stop`、`/api/open`、`/api/new`、`/api/click` 为 `POST`，请求体为 JSON。

| 方法与路径 | 参数 | 说明 |
|---|---|---|
| `GET /api/ping` | — | 公开探活，返回 `{"ok": true, "name": "claude-desktop-web"}` |
| `GET /api/sessions` | — | 会话布局 `{layout, archived}`：`layout` 为分组/工作区/会话树（含 `status`、`children`、`doneAt` 等） |
| `GET /api/transcript` | `session=<sid>`、`after=<已读条数>`；或 `before=<起始下标>`+`limit=<条数>` 向上加载更早消息（默认/最大窗口 60/200 条） | 增量读取会话消息：`{total, start, messages, session, status, hasEarlier}`；消息 `kind` 为 `text` / `files` / `thinking`。`thinking` 是同一 assistant 回合合并后的思考块：`text`（超 3000 字截断保留首尾）、`parts`（合并段数）、`chars`（原文总字数）、`truncated`。`after` 与 `start`/`total` 为服务端条目下标，客户端用 `base + msgs.length` 续读 |
| `GET /api/events` | `session=<sid>`（订阅该会话 transcript 增量，可选）、`sessions=0`（不订阅会话列表，默认订阅）、`t`/`k`（或 `X-Token`/`X-Key` 头） | SSE 推送（`text/event-stream`，chunked 长连接）。事件：`hello` `{seq, epoch, sessionsVersion, session?, total?, status?, title?}`；`transcript` `{seq, session, start, total, messages, status, title, reset?}`（覆盖 `[start, total)` 切片，含合并 thinking 块的原地更新）；`sessions` `{seq, version, layout, archived}`；`resync`（慢消费者积压后要求重取）。每帧带 `id: <epoch>-<seq>`；每 10s 发送 `: hb` 注释心跳保活（nginx `proxy_read_timeout 300s`）；重连后客户端按 hello/`after=` 补齐 |
| `GET /api/state` | — | 桌面端 UI 状态：`{ok, active_sid, active_title, has_prompt, has_stop, prompt, foreground}` |
| `POST /api/send` | `{session, text, images?: [{data_b64}], files?: [{name, data_b64}]}` | 向指定会话发送（纯文本上限 20000 字）；图片会先落临时文件再粘贴进输入框；附件由桥存入 `%TEMP%\claude-desktop-web-uploads` 后经桌面端「Add files or photos」挂成附件（最多 6 个、单个 ≤ 20MB、请求体上限约 55MB） |
| `POST /api/stop` | `{session}` | 点击桌面端 Stop 停止生成 |
| `POST /api/open` | `{session}` | 在桌面端侧栏切换/打开该会话 |
| `POST /api/new` | `{ws, text?, images?, files?}` | 在指定工作区新建会话并可选发送首句（同样支持图片与附件） |
| `GET /api/actions` | — | 当前可点击的审批按钮名称：`{ok, actions: ["Allow", ...]}` |
| `POST /api/click` | `{name}` | 点击审批按钮 |
| `GET /api/file` | `session`、`path`、`t`、`k` | 读取会话里的附件/图片（仅允许该会话消息引用过的路径） |
| `GET /api/embed` | `session`、`ref`、`t`、`k` | 读取用户消息里内嵌的图片 |
| `GET/POST/PUT/DELETE/PATCH/HEAD/OPTIONS /web/<port>/<path>` | `t`、`k` 或 cookie | 调试网页转发到电脑 `127.0.0.1:<port>`（端口 1024–65535，不含 8787）；支持 WebSocket 升级（Vite HMR） |

错误与边界：

- 未认证/认证失败：`401`（或限速时 `429`）；非法端口：`400`；目标端口无服务：`502`（浏览器访问返回友好中文提示页，API 请求返回 JSON）。
- `/api/...` 路径由桥保留；调试页发出的同源 `/api/...` 默认转发给 dev 端口（条件：带有效 dev cookie 且不带桥凭据），或由 App/网页把地址改写到 `/web/<port>/api/...`。

---

## 调试网页转发（手机看电脑上的本地页面）

场景：在电脑上跑着 Vite / 任意开发服务器（`127.0.0.1:5173`、`4173`、`3000`…，绑定 localhost 即可），想在手机上看效果、点按钮、调接口。

- **入口**：`<当前配置的服务器地址>/web/<端口>/?t=<访问码>&k=<长密钥>`。配的是局域网就走局域网地址，配的是阿里云中转就走 HTTPS 中转。
- **鸿蒙 App**：设置页底部「调试网页」填端口（默认 5173）→「打开调试网页」，或直接点会话消息里的 `http://localhost:<端口>/...` 链接，都会进入 **App 内置 ArkWeb 调试页**（`DevWebView.ets`）：
  - 入口页面经桥转发到电脑的 `127.0.0.1:<端口>`；
  - 文档启动时注入脚本（`runJavaScriptOnDocumentStart`）改写页面发出的 `fetch` / `XMLHttpRequest` / `WebSocket` / `EventSource` / `sendBeacon`：
    同源路径（含 `/api/...`）→ `<服务器>/web/<端口>/<路径>?t=&k=`；`localhost / 127.0.0.1 / 0.0.0.0 / [::1]` 上其它端口的请求 → `<服务器>/web/<该端口>/…`；WebSocket 同规则并改用 `ws/wss`。
  - 绝对路径静态资源（`/app/...`、`/@vite/client` 等）凭 cookie 路由到同一 dev 端口。
- **网页版 PWA**：Markdown 中的 `http://localhost:<端口>/…` 会被改写为 `/web/<端口>/…`；`/api/...` 请求凭 dev cookie 转发到 dev 端口。
- **支持任意端口**：1024–65535 均可，无需预先登记；`8787`（桥自己）与 1024 以下不允许。

---

## 鸿蒙原生客户端（harmony-client/）

ArkTS / ArkUI Stage 模型，非 WebView 套壳。功能：会话树（分组/工作区/子会话折叠）、搜索、进行中 / 默认筛选（「进行中」在第一位且默认选中）、刚完成标记、聊天（SSE 推送 + 轮询兜底、合并 thinking 折叠块、首屏 60 条 + 加载更早、List 渲染、Markdown、图片/附件、可点链接、发图、停止、审批按钮、按工作区新建会话）、连接设置（服务器地址 + 访问码 + 长密钥，本地 prefs 保存）、内置 ArkWeb 调试页。

- **构建**：安装 DevEco Studio（含 HarmonyOS SDK）→ 打开 `harmony-client/` → 登录华为账号并勾选自动签名 → `Run ▶`；或命令行（DevEco 默认装于 `D:\DevEcoStudio`）：
  ```powershell
  $env:DEVECO_SDK_HOME = "D:\DevEcoStudio\sdk"; $env:JAVA_HOME = "D:\DevEcoStudio\jbr"
  D:\DevEcoStudio\tools\hvigor\bin\hvigorw.bat --mode module -p product=default assembleHap --no-daemon
  ```
  产物：`entry/build/default/outputs/default/entry-default-signed.hap`。
- **安装**：`hdc install -r entry-default-signed.hap`（USB 或无线调试）。
- 更多说明见 [`harmony-client/README.md`](harmony-client/README.md)。

---

## 公网中转（relay/，可选）

家里电脑无公网 IP 时，用一台有公网 IP 的 Linux 服务器（如阿里云）做中转：

```
手机 ──HTTPS:8444──▶ 服务器 nginx ──▶ 127.0.0.1:8787（服务器回环，由 ssh -R 绑定）──▶ 家里 PC bridge.py
```

- 家里 PC：`relay/supervisor.py` 守护 `ssh -N -R 127.0.0.1:8787:127.0.0.1:8787 claude-relay@<SERVER_IP>`，断线 2–30 s 退避重连；`relay/config.json` 配置服务器地址。
- 服务器：专用受限账号 `claude-relay`（仅允许 remote forward、`permitlisten=127.0.0.1:8787`、无 TTY、强制 nologin）；nginx 站点反向代理到 `127.0.0.1:8787`，WebSocket 升级通过 `map $http_upgrade $connection_upgrade` 支持（`nginx-websocket-map.conf` + `nginx-claude-relay.conf`）。
- 部署步骤、安全清单、运维与回滚见 [`relay/README.md`](relay/README.md)。

---

## 已知限制与排错

- **依赖桌面端 UI 文本**：UIA 依赖 Claude Desktop 的界面元素名（"Prompt" 输入框、Stop 按钮、侧栏条目、`Allow`/`Deny` 按钮、`New session in <工作区>`），桌面端升级后可能需要调整 `uia_helper.ps1`。
- **锁屏**：Windows 锁屏后无法聚焦窗口，纯文字发送走 UIA 兜底可用，发图/部分操作需要电脑解锁；建议关闭自动锁屏（`powercfg` 显示器/睡眠超时设为 0、关闭屏保）。
- **`发送失败 cannot_focus`**：多为桌面未解锁或窗口无法置前；桥内部已做多策略置前重试。
- **调试页 502「目标计算机积极拒绝」**：电脑上该端口没有服务在监听（开发服务器没启动，或用了默认端口之外的端口）；先启动开发服务器再刷新。
- **调试页接口 500**：请求已到达 Vite，但其后端（如 `vite.config` 里代理的 `127.0.0.1:5088`）没有启动。
- **网页版 PWA 的 Service Worker / 通知**需要 HTTPS（`relay/` 或 Tailscale Serve 等）；局域网 HTTP 下页面可用但无法安装/通知。
- **PowerShell 5.1 脚本**（`uia_helper.ps1`、`*.ps1`）含中文时必须保存为 **UTF-8 with BOM**，否则乱码。
- **大会话**：首次打开某个大 JSONL（数百 MB）时桥会整文件解析一次（378 MB 实测约 1.4s），之后只增量读取；首屏只返回最近 60 条，顶部「加载更早消息」按 `before=` 每次再取 60 条；同一回合 thinking 合并 + 截断后大会话条目数约为合并前的 1/4，缓存按 40M 字符预算 LRU 淘汰。
- **同步模式**：已由纯轮询升级为 SSE 推送（聊天/列表近实时）+ 轮询自动兜底（推送断开或不可用时聊天回到 900ms、列表回到 5s；推送在线时仅保留 20s/30s 低频安全轮询）。App 的审批按钮（`/api/actions`）仍为 2.2s 轮询。
- **thinking 显示**：同一 assistant 回合的多个 thinking 块合并为一条「思考过程」块（默认折叠，单行预览最新思考内容末尾（一屏内自适应，半角/全角计宽），并随推送实时刷新；展开后默认跟随到底部，上滑阅读时不被拉回；超长截断保留首尾）。网页版与 App 行为一致；旧会话无 thinking 不受影响。

---

## 许可

个人项目，未声明许可证；如需复用请自行评估风险（通过 UI 自动化操作桌面应用可能随版本变化而失效）。
