# Claude 桌面 · 鸿蒙原生客户端（HarmonyOS 7 / ArkTS）

配合 `claude-desktop-web` 桥使用的**原生 App**（ArkUI，不是 WebView 嵌网页）。
通过桥的 HTTP 接口实现：会话树（分组/工作区/子会话折叠）、搜索、聊天（Markdown 渲染、图片/附件显示）、
发送/停止、发图（相册选图）、发任意文件附件（📎 文件选择器，最多 6 个、单个 ≤ 20MB、总计约 ≤ 30MB，经桌面端「Add files or photos」挂成附件）、按工作区新建会话、审批按钮、连接设置（服务器地址 + 令牌，本地保存）。

## 目录结构

```
harmony-client/
├── AppScope/                     应用级配置与图标
├── build-profile.json5           工程构建配置（SDK 版本 5.0.0(12)，新 IDE 打开可直接升级）
├── hvigorfile.ts / hvigor/       构建脚本
├── oh-package.json5
└── entry/
    ├── build-profile.json5
    ├── hvigorfile.ts / oh-package.json5
    └── src/main/
        ├── module.json5          权限(INTERNET)、入口 Ability、网络明文配置
        ├── resources/            字符串、颜色、图标、network_config.json
        └── ets/
            ├── entryability/EntryAbility.ets
            ├── pages/Index.ets           入口页：设置 / 会话列表 / 聊天 三态切换 + 新建会话弹窗
            ├── components/SessionList.ets 会话树（折叠、搜索、＋新建）
            ├── components/ChatView.ets    聊天页（SSE 推送+轮询兜底、List 渲染、首屏 60 条+加载更早、Markdown、思考过程折叠块、图片、发图/发附件📎、停止、审批条）
            ├── components/ThinkBlock.ets  合并「思考过程」折叠块（尾部预览、展开跟随底部、长按复制）
            ├── model/Models.ets / Api.ets 数据类型与 HTTP 封装（对接 /api/*）
            ├── model/Push.ets             SSE 客户端（http.requestInStream 流式解析）
            └── util/Theme.ets / Fmt.ets / Md.ets  主题色、时间与统计、Markdown 解析
```

## 在 DevEco Studio 里安装到手机（一次性步骤）

1. 安装 **DevEco Studio**（华为开发者官网下载，HarmonyOS 5+/6+/7 对应版本即可），首次启动按提示装好 HarmonyOS SDK。
2. `File → Open` 打开本 `harmony-client` 文件夹，等待右下角 sync 完成。
   - 若提示 `compatibleSdkVersion` / hvigor 模型版本需要升级，点 **Sync / Upgrade** 接受即可。
3. 配置签名：`File → Project Structure → Signing Configs`，勾选 **Automatically generate signature**，登录你的华为账号（需实名认证的开发账号，免费）。调试证书只会绑定你连着的那台手机。
4. 手机端：开启**开发者模式**（设置→关于手机→连点版本号），`系统和更新 → 开发人员选项` 里打开 **USB 调试**（或用 DevEco 的无线调试），USB 连电脑并在手机上确认授权。
5. 顶栏选设备为你手机、模块 `entry`，点 **Run ▶**。首次编译打包 `.hap` 并安装到手机。

> 没签名的手机会拒装；自动签名就是官方给"自己开发的软件装到自己手机"的通道，不需要上架应用市场。

## 首次打开 App

- 首次打开服务器地址为示例占位（`http://192.168.1.100:8787`），访问码与长密钥请按桥的 `state.json` 里的 `token` / `key` 填写。
- 右上角 ⚙ 可修改：手机与电脑在同一局域网时直接填 `http://<电脑IP>:8787`；
  可用自己的 HTTPS 入口（如反向代理 / 阿里云中转，见 `relay/README.md`）填该地址 + 同样的访问码和长密钥。
- 点「保存并连接」进入会话列表。
- 设置页底部「调试网页」：填电脑上开发服务器端口（Vite 默认 5173），点「打开调试网页」会在 **App 内置的 ArkWeb 调试页**（`components/DevWebView.ets`）打开
  `<当前配置的服务器地址>/web/<端口>/?t=…&k=…`（配阿里云走阿里云 HTTPS，配局域网走局域网），经桥转发到电脑 `127.0.0.1:<端口>`。
  DevWebView 用文档启动脚本（`runJavaScriptOnDocumentStart`）改写页面发出的 fetch/XHR/WebSocket/EventSource：
  同源 `/api/...` 等路径与 `localhost:<任意端口>` 的 API 调用都改写到 `/web/<端口>/...` 经当前服务器转发（如 Vite `/api` 再代理到后端），
  因此不只是打开一个静态 URL，页面里的接口调用也能通；绝对路径静态资源与 HMR WebSocket 同样经桥/ cookie 路由。
- 聊天消息里的链接可直接点击：`http://localhost:<端口>/...`、`http://127.0.0.1:<端口>/...`、`devweb://<端口>/...`、`/web/<端口>/...`
  会在 App 内置 DevWebView 中打开（配阿里云走阿里云，配局域网走局域网）；指向 8787 的本机地址改写为 `<base>/...`；
  其它 `http(s)` 外链仍交给系统浏览器。网页版 `web/index.html` 也支持把 localhost 链接改写为 `/web/<端口>/`（系统浏览器打开，同源 `/api/...` 靠桥的 dev cookie 路由）。

## 说明

- 发送/停止/新建/审批/发图走的都是桥的接口，桌面端锁屏时纯文字发送会自动走 UIA 兜底（发图仍需电脑解锁）。
- 本地通知（`util/Notify.ets`）：首次启动申请通知权限；会话从「工作中」变为完成、或出现审批按钮（Allow/Deny 等）时发系统通知（同一会话完成只提醒一次；正在看该会话时不打扰）。点通知通过 WantAgent 带 `sid`/`title` 拉起 `EntryAbility`（onCreate/onNewWant 写入 AppStorage `openSid/openTick`），Index 自动切到该会话。设置页有「任务完成 / 需要审批时通知」开关和「发送测试通知」按钮。注意：这是本地通知，依赖 App 进程存活（前台或短时后台）；锁屏长时间后台的实时推送属于 Push Kit 范畴，未做。
- 服务卡片（`entryformability/EntryFormAbility.ets` + `widget/pages/WidgetCard.ets` + `resources/base/profile/form_config.json`，2*2 与 4*4）：显示「进行中 N / 空闲」和最新进行中（或最近）会话标题；App 收到会话推送时通过 `util/Widget.ets` 用 `formProvider.updateForm` 刷新已添加的卡片，并把最近数据缓存到 prefs `card_cache`；卡片上的「刷新」按钮发 message 事件，由 FormExtensionAbility 读 prefs 里的服务器地址与凭据直接请求 `/api/sessions` 刷新（失败显示未连接/未配置）；点卡片通过 router 事件带 `sid`/`title` 打开 App 直达会话。在桌面长按 → 服务卡片/卡片 里添加「Claude 桌面」。
- 通知栏快捷审批：`Notify.notifyActions` 发布的「Claude 需要你的确认」通知带有 `actionButtons`（最多 3 个，即桥 `/api/actions` 返回的按钮名，如 Allow/Deny），每个按钮用独立 WantAgent 携带 `click_action`/`sid`/`title`/`nid` 拉起 `EntryAbility`；`Index.handlePendingAction` 直接调 `Api.clickAction(name)`，成功后取消该通知并打开对应会话（冷启动/热启动都处理）。
- 分享即发送：`EntryAbility` 的 skills 增加了 `ohos.want.action.sendData` / `sendMultipleData`（text/plain、image/*、application/*、*/*）；`handleShareWant` 优先用 Share Kit `systemShare.getSharedData(want)` 取记录（content/uri），回退读 `shareText`、`ohos.want.params.TEXT`、`ohos.extra.param.key.shareText`、`content` 与 `ability.params.stream` 里的 URI；结果写入 AppStorage `sharePayload` 并 `shareTick++`。`Index.consumeShare` 读取 URI 内容为附件（单个 ≤20MB、最多 6 个），弹出「发送到会话」选择器（最近 24 个未归档会话，工作中会标注），点会话即 `Api.send(text, [], files)`，成功后跳到该会话；返回键关闭弹窗。可用 `hdc shell aa start -b com.juzika.claudedesktop -a EntryAbility -A ohos.want.action.sendData -t text/plain --ps shareText "hello"` 测试。
- 实况窗（Live View Kit，`util/LiveView.ets`）：Index 每次布局更新时按「进行中数量 + 首个进行中会话标题」调用 `liveViewManager.startLiveView / updateLiveView / stopLiveView`（固定 `id=20270101`、`event='CLAUDE_TASK'`、递增 sequence；primary 带 clickAction WantAgent + PickupLayout（title/content/descPic 用内置 96×96 橙色气泡 PixelMap）；capsule 为 TextCapsule（icon 同 PixelMap、title/content、橙色背景））。全部空闲时 stop。**需要先在华为开发者联盟为该应用申请实况窗权益（场景 event 要与申请一致）；未开通时系统返回 1003500005，代码会置 unsupported 并写入设置页诊断后不再重试**，其余功能不受影响。
- 发送后自动收起键盘：`ChatView.doSend` 成功后调用 `inputMethod.getController().stopInputSession()` 并清除输入框焦点。
- 图标：AppScope `app_icon.png`、entry 分层图标 `foreground.png`/`background.png`、启动页 `startIcon.png` 均为浅色系（奶油底 #FDFBF7→#F2ECE1 + 橙色 #D67452→#BE5838 对话气泡 + 白色 C）。
- 稳定性与体验：`EntryAbility` 监听前后台（`fgTick`）与网络变化（`netTick`，需 `ohos.permission.GET_NETWORK_INFO`），页面据此立即重建 SSE 并补拉；`Push.ets` 带 30s 心跳看门狗；`Api.ets` 对 GET 失败自动重试一次、`/api/send` 读超时 180s、错误信息分类（超时/解析/无法连接/429…）；`util/Diag.ets` 记录推送/同步状态与最近事件，设置页底部「连接诊断」可查看并长按复制。会话体验：按会话保存草稿（prefs `draft_<sid>`）、多行 `TextArea` 输入、会话列表 `Refresh` 下拉刷新、分组/子会话折叠状态持久化（prefs `closedGroups`/`openNodes`）、消息气泡长按复制、图片点击全屏预览（原生 `Swiper` 多图浏览：左右滑动切换会话内全部图片，含页码「i / n」、底部圆点、✕ 关闭、点图关闭）、附件点击用系统打开、推送断开时聊天页顶部显示「推送重连中，暂用轮询」提示。
- **同步模式**：前台使用 SSE 推送（`GET /api/events`，`model/Push.ets` 用 `http.requestInStream` 流式解析）：聊天页订阅该会话 transcript 增量，列表页订阅会话/状态变化；推送断开或不可用时自动回退到原有轮询（聊天 900ms、列表 5s），推送在线时仅保留 20s/30s 低频安全轮询；审批按钮仍为 2.2s 轮询。断线重连后通过 `/api/transcript?after=` 与 `/api/sessions` 补齐。后台推送仍需华为 Push（未接）。
- **thinking 过程块**：服务端把同一 assistant 回合的多个 thinking 合并为一条（超长截断保留首尾，≤ 约 3k 字）。App 的 `ThinkBlock` 默认折叠为单行：「▸ 思考过程 + 最新思考内容末尾预览（按宽度自适应一屏）」，随推送实时刷新；点击展开全文（内部滚动、默认跟随到底部看最新；上滑阅读历史时不强制拉回，回到底部恢复跟随；长按可选/复制文本），再点标题收起；列表 key 稳定（按消息时间戳）不因文本增长重建、展开状态与滚动位置保持。
- **会话列表**：筛选标签顺序为「进行中」第一、「默认」第二，每次打开 App / 从聊天或设置返回列表都默认选中「进行中」。
- **大会话**：聊天首屏只取最近 60 条，顶部提供「加载更早消息」（`before=` 每次再取 60 条，保持当前可见位置）；列表用 `List` 渲染并初始定位到底部。
- **长消息折叠**：`ChatView` 中长度 ≥ 600 字的文本消息（助手回复与用户消息）默认折叠为最多 8 行预览 +「展开全文 · N 字」，点击展开全文、底部「收起 ▴」再折叠；最新一条助手回复默认展开（更早的自动折叠）。上滑查看历史时右下角出现悬浮「↓ 回到底部」按钮，点击直接滚到最新并恢复自动跟随。
- **进行中父子层级**：桥 `/api/sessions` 在子会话（`spawnedFrom`）为 working 时，沿 `parentId` 链把祖先会话同样标为 working（桌面端父会话等待子会话回报时任务仍未结束）；App「进行中」标签页保留层级，工作中的子会话缩进挂在父会话下方（父会话显示 ▼）。
- **用户消息去噪**：桥解析 user 记录时会剥离并隐藏桌面端注入的内部块（`system-reminder` / `task-notification` / `side-sessions-event` / `cross-session-message` / `local-command-caveat` / `local-command-stdout` / `user-prompt-submit-hook`），纯注入记录不再显示成橙色用户气泡；`<command-name>` + `<command-args>` 还原成 `/命令 参数` 显示；`/compact` 后的续接摘要（`isCompactSummary`）单独渲染为默认折叠的「📦 上下文压缩摘要（系统生成）」卡片；Claude 工作期间发来的中途消息（`attachment.type=queued_command`、`humanTurn=true`）还原为普通用户消息，不再只停留在半透明 pending 气泡或重新进入后消失。
- **下一步推荐框**：桥解析 `mcp__ccd_turn__wrap_up`（`recap` 小结 / `ask` 问题 / `actions: [{label, action}]` 按钮），生成 `kind: "wrapup"` 消息；App 渲染为「下一步」卡片：小结 + 问题 + 按钮（第一个按钮为实心主色，其余为描边），点按钮调用 `/api/send` 把按钮文字作为用户回复直接发出（等同于在 PC 端点击）。
- **任务清单卡片**：桥解析 transcript 里的 `mcp__ccd_turn__update_plan`（及 `TodoWrite`）tool_use，生成 `kind: "todo"` 消息（`todos: [{content, status}]`，status 为 `pending/in_progress/completed`）；同一份清单（条目文案一致）后续只改状态时原地更新最近一张卡片，条目变化则新增一张。App 聊天页渲染白色卡片「☑ 任务清单 + 已完成 x/y」，完成项 ✓ 绿色、进行中 ◐ 橙色加粗、待办 ○ 灰色，随推送实时刷新，长按可复制为 `[x]/[~]/[ ]` 文本。
- **计划（plan）卡片**：bridge 解析 transcript 里的 `ExitPlanMode` tool_use（`input.plan`，缺省时回退读 `planFilePath` 指向的 .md），生成 `kind: "plan"` 的消息并配 `status`（`pending` 待确认 / `approved` 已批准 / `rejected` 未采纳 / `closed`）；随后匹配 `tool_result` 更新状态并触发推送。App 聊天页以橙色虚线边框卡片展示「📋 计划 + 状态标签 + Markdown 正文」，长计划遵循同一折叠规则（最新一条默认展开，历史折叠为 8 行预览），状态变化实时刷新。
- **编译状态**：已在本机用 DevEco Studio 26.0.1.470（内置 HarmonyOS 26.0.1 / API 26 SDK）命令行编译通过，产物 `entry/build/default/outputs/default/entry-default-unsigned.hap`。复现：`build.bat`（或 `hvigorw.bat --mode module -p product=default assembleHap --no-daemon`，需设 `DEVECO_SDK_HOME=D:\DevEcoStudio\sdk`、`JAVA_HOME=D:\DevEcoStudio\jbr`）。
- 装机：`.hap` 必须签名后经 hdc（USB 或同网"无线调试"）安装——在 DevEco 里登录华为账号 → 勾选 Automatically generate signature（自动签名）→ Run；或自动签名生成配置后命令行 `hdc install` 已签名的 hap。直接发 `.hap` 文件给手机无法安装。
