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
- 服务卡片（`entryformability/EntryFormAbility.ets` + `widget/pages/WidgetCard.ets` + `resources/base/profile/form_config.json`，2*2 与 4*4）：显示「进行中 N / 空闲」、最新进行中（或最近）会话标题、**最近一个待触发的定时提醒**（`remind` 任务标题 + `remindWhen` 「今天/明天 HH:mm · 还有 X 小时 Y 分」、多个时附「共 N 个」）以及 `lastRun` 上次运行结果摘要（如「上次：提醒测试 · 该喝水啦！」）；App 收到会话/定时推送或轮询时通过 `util/Widget.ets` 用 `formProvider.updateForm` 刷新已添加的卡片（`computeRecord(layout, schedules)`），并把最近数据缓存到 prefs `card_cache`；卡片上的「刷新」按钮发 message 事件，由 FormExtensionAbility 读 prefs 里的服务器地址与凭据直接请求 `/api/sessions` 与 `/api/schedules` 刷新（失败显示未连接/未配置）；点卡片通过 router 事件带 `sid`/`title` 打开 App 直达会话。在桌面长按 → 服务卡片/卡片 里添加「Claude 桌面」。另有独立的提醒卡片「Claude 定时提醒」（`widget/pages/RemindCard.ets`，form name `remind`，2*2/4*4）：大字号显示最近一个待触发提醒（标题 + 时间/倒计时）+「知道了」按钮（无提醒时显示「暂无待触发的定时提醒」和上次运行摘要）。点「知道了」通过 `postCardAction message {msg:'ack', id, at}` → `EntryFormAbility.onFormEvent` → `Widget.ackReminder` 把「任务 id → 该次 nextRunAt」记到应用沙箱文件 `files/remind_acks.json`（不用 prefs，避免卡片扩展进程与 App 进程互相覆盖）并立即刷新所有卡片：该提醒消失、下一个未读提醒顶上来；下次运行时间变了（如明天的新一轮）提醒会重新出现；App 刷新卡片时（`computeRecord`）同样按 acks 文件过滤。多个任务时：标题显示「定时提醒 · N 个」，最多列出 3 条（每条各自一个「知道了」，点哪条消哪条），更多时显示「还有 N 个，打开 App 查看」；只剩 1 条时回到大字居中样式。`Widget.ets` 另在沙箱文件 `files/remind_sched.json` 缓存最近一次定时任务列表供卡片端「知道了」后重算；原有「Claude 桌面」卡片只显示最近一条（`remindWhen` 附「共 N 个」）。
- 通知栏快捷审批：`Notify.notifyActions` 发布的「Claude 需要你的确认」通知带有 `actionButtons`（最多 3 个，即桥 `/api/actions` 返回的按钮名，如 Allow/Deny），每个按钮用独立 WantAgent 携带 `click_action`/`sid`/`title`/`nid` 拉起 `EntryAbility`；`Index.handlePendingAction` 直接调 `Api.clickAction(name)`，成功后取消该通知并打开对应会话（冷启动/热启动都处理）。
- 分享即发送：`EntryAbility` 的 skills 增加了 `ohos.want.action.sendData` / `sendMultipleData`（text/plain、image/*、application/*、*/*）；`handleShareWant` 优先用 Share Kit `systemShare.getSharedData(want)` 取记录（content/uri），回退读 `shareText`、`ohos.want.params.TEXT`、`ohos.extra.param.key.shareText`、`content` 与 `ability.params.stream` 里的 URI；结果写入 AppStorage `sharePayload` 并 `shareTick++`。`Index.consumeShare` 读取 URI 内容为附件（单个 ≤20MB、最多 6 个），弹出「发送到会话」选择器（最近 24 个未归档会话，工作中会标注），点会话即 `Api.send(text, [], files)`，成功后跳到该会话；返回键关闭弹窗。可用 `hdc shell aa start -b com.juzika.claudedesktop -a EntryAbility -A ohos.want.action.sendData -t text/plain --ps shareText "hello"` 测试。
- 实况窗（Live View Kit，`util/LiveView.ets`）：Index 每次布局更新时按「进行中数量 + 首个进行中会话标题」调用 `liveViewManager.startLiveView / updateLiveView / stopLiveView`（固定 `id=20270101`、`event='CLAUDE_TASK'`、递增 sequence；primary 带 clickAction WantAgent + PickupLayout（title/content/descPic 用内置 96×96 橙色气泡 PixelMap）；capsule 为 TextCapsule（icon 同 PixelMap、title/content、橙色背景））。全部空闲时 stop。**需要先在华为开发者联盟为该应用申请实况窗权益（场景 event 要与申请一致）；未开通时系统返回 1003500005，代码会置 unsupported 并写入设置页诊断后不再重试**，其余功能不受影响。
- 发送后自动收起键盘：`ChatView.doSend` 成功后调用 `inputMethod.getController().stopInputSession()` 并清除输入框焦点。
- 图标：AppScope `app_icon.png`、entry 分层图标 `foreground.png`/`background.png`、启动页 `startIcon.png` 均为浅色系（奶油底 #FDFBF7→#F2ECE1 + 橙色 #D67452→#BE5838 对话气泡 + 白色 C）。
- 稳定性与体验：`EntryAbility` 监听前后台（`fgTick`）与网络变化（`netTick`，需 `ohos.permission.GET_NETWORK_INFO`），页面据此立即重建 SSE 并补拉；`Push.ets` 带 30s 心跳看门狗；`Api.ets` 对 GET 失败自动重试一次、`/api/send` 读超时 180s、错误信息分类（超时/解析/无法连接/429…）；`util/Diag.ets` 记录推送/同步状态与最近事件，设置页底部「连接诊断」可查看并长按复制。会话体验：按会话保存草稿（prefs `draft_<sid>`）、多行 `TextArea` 输入、会话列表 `Refresh` 下拉刷新、分组/子会话折叠状态持久化（prefs `closedGroups`/`openNodes`）、消息气泡长按复制、图片点击全屏预览（原生 `Swiper` 多图浏览：左右滑动切换会话内全部图片，含页码「i / n」、底部圆点、✕ 关闭、点图关闭）、附件点击用系统打开、推送断开时聊天页顶部显示「推送重连中，暂用轮询」提示。
- **同步模式**：前台使用 SSE 推送（`GET /api/events`，`model/Push.ets` 用 `http.requestInStream` 流式解析）：聊天页订阅该会话 transcript 增量，列表页订阅会话/状态变化；推送断开或不可用时自动回退到原有轮询（聊天 900ms、列表 5s），推送在线时仅保留 20s/30s 低频安全轮询；审批按钮仍为 2.2s 轮询。断线重连后通过 `/api/transcript?after=` 与 `/api/sessions` 补齐。后台推送仍需华为 Push（未接）。
- ~~thinking 过程块~~：已按要求移除——桥不再解析 `thinking` 块（不合并/不截断，省算力），手机端也不再显示思考内容，改为底部「实时动作条」（见下）。
- **会话列表**：筛选标签依次为「固定」「进行中」「默认」「定时」；最后选中的标签会记住（prefs `listTab`，允许值 active/all/pinned/sched，未知值回退 active），从聊天或设置返回列表、重启 App 后仍停留在上次的标签。每个会话行右侧有 ☆/★ 按钮，点一下把该会话固定到「固定」标签页（再点取消，金色 ★ 表示已固定），固定列表按固定顺序平铺展示，保存在本机 prefs `pinnedSessions`（不走桌面端置顶）。
- **大会话**：聊天首屏只取最近 60 条，顶部提供「加载更早消息」（`before=` 每次再取 60 条，保持当前可见位置）；列表用 `List` 渲染并初始定位到底部。
- **长消息折叠**：`ChatView` 中长度 ≥ 600 字的文本消息（助手回复与用户消息）默认折叠为最多 8 行预览 +「展开全文 · N 字」，点击展开全文、底部「收起 ▴」再折叠；最新一条助手回复默认展开（更早的自动折叠）。上滑查看历史时右下角出现悬浮「↓ 回到底部」按钮，点击直接滚到最新并恢复自动跟随。
- **进行中父子层级**：桥 `/api/sessions` 在子会话（`spawnedFrom`）为 working 时，沿 `parentId` 链把祖先会话同样标为 working（桌面端父会话等待子会话回报时任务仍未结束）；App「进行中」标签页保留层级，工作中的子会话缩进挂在父会话下方（父会话显示 ▼）。
- **截图与操作汇总**：桥解析 tool_result 里的图片（Claude 用 Read 查看的截图等）生成 `kind:"image"` 消息，同一轮连续截图合并成一条（最多 24 张），手机端以 84×84 小缩略图网格（一排多个）展示，点开放大并可左右滑；生成/编辑的文档类产物（`.md/.markdown/.txt/.pdf/.docx/.xlsx/.pptx/.csv`，每轮每文件一次）生成 `kind:"files"` 文件卡片，点 📄 在 App 内打开（md 用 Markdown 渲染、其它文本等宽字体，可复制；二进制/图片走系统打开）；Edit/Write/Bash 工具结果汇总到本轮最后一条助手文本消息的 `acts` 字段（新建/编辑文件数、命令数、卡住数、其他操作数、diff 增删行数），手机端在气泡底部显示为一行灰色小字「新建 N 个文件 · 编辑 N 个文件 · 运行 N 条命令 · 其他 N 个操作 +X −Y」。`/api/file` 对 md/txt/csv/json/log/html 改为 inline 便于浏览器直接查看。
- **实时动作条（替代思考块）**：手机端不再显示「思考过程」块（保持解析但界面隐藏）；桥在 transcript 中追踪未收到 `tool_result` 的 `tool_use`（`__pending__:`），在 working 状态时通过 `/api/transcript` 的 `activity` 字段和 SSE `transcript`/`hello` 帧下发当前动作（`Bash→正在运行命令`、`Read/Edit/Write→正在读取/编辑/写入 文件名`、`Grep/Glob→正在搜索文件`、`WebFetch→正在查询网页`、`Task→正在调用子代理` 等）及开始时间戳；聊天页底部显示 `● 正在运行命令 7s`，每秒本地刷新耗时，动作结束/空闲后隐藏（无 pending 工具时回退到「Claude 正在处理…」）。
- **用户消息去噪**：桥解析 user 记录时会剥离并隐藏桌面端注入的内部块（`system-reminder` / `task-notification` / `side-sessions-event` / `cross-session-message` / `local-command-caveat` / `local-command-stdout` / `user-prompt-submit-hook`），纯注入记录不再显示成橙色用户气泡；`<command-name>` + `<command-args>` 还原成 `/命令 参数` 显示；`/compact` 后的续接摘要（`isCompactSummary`）单独渲染为默认折叠的「📦 上下文压缩摘要（系统生成）」卡片；Claude 工作期间发来的中途消息（`attachment.type=queued_command`、`humanTurn=true`）还原为普通用户消息，不再只停留在半透明 pending 气泡或重新进入后消失。
- **下一步推荐框**：桥解析 `mcp__ccd_turn__wrap_up`（`recap` 小结 / `ask` 问题 / `actions: [{label, action}]` 按钮），生成 `kind: "wrapup"` 消息；App 渲染为「下一步」卡片：小结 + 问题 + 按钮（第一个按钮为实心主色，其余为描边），点按钮调用 `/api/send` 把按钮文字作为用户回复直接发出（等同于在 PC 端点击）。
- **定时任务新建/删除**：桌面端定时任务状态由桌面 App 进程持有（外部改 `scheduled-tasks.json` 会被内存状态覆盖），因此桥通过一个专用会话「手机定时任务助手」（首用自动新建，sid 存本机 `schedules_helper.json`，已 gitignore）让桌面端 Claude 调用官方 `mcp__scheduled-tasks__create_scheduled_task` / `delete_scheduled_task`：`POST /api/schedules/create` 接收 `{text}`（自然语言原话，桥附带当前本地时间交给 Claude 自行理解并按需生成 cronExpression / fireAt / 手动任务）或旧的 `{title,prompt,kind,time,date,dow}` 结构化参数；`POST /api/schedules/delete` 接收 `{id}`；等待任务文件变化确认结果（最长 90~120 秒，期间如出现 Allow 审批按钮自动点击）。App「定时」页顶部只有一个输入框 +「创建」按钮（输入一句话即可，提交后提示等待桌面端 Claude 处理约 5~30 秒）；任务卡片左滑露出红色「删除」，滑过阈值松手直接删除（也可以点露出的「删除」）。
- **定时任务标签页**：桥新增 `GET /api/schedules`（读桌面端 `scheduled-tasks.json` + 带 `scheduledTaskId` 的运行会话记录），返回每个任务的标题/描述/启用状态/cron 或 fireAt/下次运行时间（桥内用 5 字段 cron 本地时间计算）/最近运行列表（运行中、成功、待确认，附 `postTurnSummary.status_detail` 摘要）；SSE 推送新增 `schedules` 事件（定时任务或运行状态变化时广播）。App 列表页第四个标签「定时」展示任务卡片（计划文案、下次运行、最近运行记录，点运行记录直达该次运行的会话）；运行结束（非 running 且未通知过）时发「⏰ 定时任务完成/待处理」本地通知，点击进入该次运行会话，已通知的运行 id 存 prefs `schedSeen`（首次启动只补发 10 分钟内刚结束的）；运行会话在布局里带 `scheduledTaskId`，跳过普通「任务已完成」通知避免重复。聊天页把定时运行首条 `<scheduled-task>` 提示词渲染为「⏰ 定时任务触发」卡片，`<routine_summary>` 包装自动剥离。
- **任务清单卡片**：桥解析 transcript 里的 `mcp__ccd_turn__update_plan`（及 `TodoWrite`）tool_use，生成 `kind: "todo"` 消息（`todos: [{content, status}]`，status 为 `pending/in_progress/completed`）；同一份清单（条目文案一致）后续只改状态时原地更新最近一张卡片，条目变化则新增一张。App 聊天页渲染白色卡片「☑ 任务清单 + 已完成 x/y」，完成项 ✓ 绿色、进行中 ◐ 橙色加粗、待办 ○ 灰色，随推送实时刷新，长按可复制为 `[x]/[~]/[ ]` 文本。
- **计划（plan）卡片**：bridge 解析 transcript 里的 `ExitPlanMode` tool_use（`input.plan`，缺省时回退读 `planFilePath` 指向的 .md），生成 `kind: "plan"` 的消息并配 `status`（`pending` 待确认 / `approved` 已批准 / `rejected` 未采纳 / `closed`）；随后匹配 `tool_result` 更新状态并触发推送。App 聊天页以橙色虚线边框卡片展示「📋 计划 + 状态标签 + Markdown 正文」，长计划遵循同一折叠规则（最新一条默认展开，历史折叠为 8 行预览），状态变化实时刷新。
- **编译状态**：已在本机用 DevEco Studio 26.0.1.470（内置 HarmonyOS 26.0.1 / API 26 SDK）命令行编译通过，产物 `entry/build/default/outputs/default/entry-default-unsigned.hap`。复现：`build.bat`（或 `hvigorw.bat --mode module -p product=default assembleHap --no-daemon`，需设 `DEVECO_SDK_HOME=D:\DevEcoStudio\sdk`、`JAVA_HOME=D:\DevEcoStudio\jbr`）。
- 装机：`.hap` 必须签名后经 hdc（USB 或同网"无线调试"）安装——在 DevEco 里登录华为账号 → 勾选 Automatically generate signature（自动签名）→ Run；或自动签名生成配置后命令行 `hdc install` 已签名的 hap。直接发 `.hap` 文件给手机无法安装。
