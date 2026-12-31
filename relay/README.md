# Claude 桌面 Web 桥 · 阿里云公网 HTTPS 中转（两层验证）

> 2026-12-31 最终方案。手机 Tailscale App（卓易通版）没有改服务器入口、进不了自建 Headscale 内网，
> 按用户决定改回**公网 HTTPS 反代 + 两层验证**（短访问码 <ACCESS_CODE> + 长密钥 K，均由桥 `bridge.py` 校验）。
> 之前的 Headscale + DERP 内网方案已整体停用，文件保留可回滚（见文末）。

## 最终手机访问地址

    https://your-domain.example:8444/?t=<ACCESS_CODE>&k=<LONG_KEY>

- 两层验证：访问码 `t` = `<ACCESS_CODE>`（`state.json` 的 `token`），长密钥 `k` = `<LONG_KEY>`（`state.json` 的 `key`）。
  两层同时正确才放行；可用 `X-Token` + `X-Key` 请求头或 `?t=…&k=…` 查询参数。缺层/错层 401；每 IP 认证失败限速仍生效（5 分钟 10 次 → 429 锁 15 分钟）。
- 首页 `https://your-domain.example:8444/?t=<ACCESS_CODE>&k=…` 打开后，前端把访问码/密钥存入浏览器 localStorage，之后直接开 `https://your-domain.example:8444/` 即可（root 静态页本身不需要认证，数据接口全部受两层保护）。
- 证书：`your-domain.example` 的 Let's Encrypt 证书（certbot webroot 自动续期，renew 后 reload nginx），手机浏览器地址栏无告警 → 可安装 PWA。

## 架构

    手机浏览器 / PWA
      │ HTTPS (443 之外的 8444，LE 证书)
      ▼
    阿里云 <SERVER_IP> · nginx :8444 (server_name your-domain.example, access_log off)
      │ proxy_pass http://127.0.0.1:8787  (仅监听在服务器回环，公网不可达)
      ▼
    阿里云 sshd 127.0.0.1:8787  ← 家里 PC 的 `ssh -N -R 127.0.0.1:8787:127.0.0.1:8787 claude-relay@<SERVER_IP>`
      ▼
    家里 PC 127.0.0.1:8787  bridge.py（state.json: token=<ACCESS_CODE> + key=长密钥；两层校验 + 失败限速）

- 公网可达的相关入口只有：**TCP 8444**（HTTPS 反代到桥，两层验证）。
- 同一台服务器上原有的其它端口/站点（443、8443 等）属于原有业务，本方案未改动它们；桥的 8787 公网不可达（安全组未放行）。
- 阿里云安全组未做任何改动（TCP 80/443/8443/8444/15555 放行，UDP 入站全封）。

## 自启与自愈

家里 PC（无需管理员）：
- 启动文件夹 `ClaudeDesktopWebBridge.vbs` → `run-hidden.vbs` → `py -3.14 -u bridge.py`（原有）。
- 启动文件夹 `ClaudeDesktopWebRelay.vbs` → `relay/run-relay.vbs` → `relay/supervisor.py`（隐藏窗口，日志 `relay/relay.log`、`relay/ssh.log`）。
  supervisor 守护上面的 ssh 反向隧道，退出后 2–30 s 退避重启（稳定运行 >120 s 后退避重置为 2 s）；ssh 带 `ServerAliveInterval=10 ×3`，断网约 30 s 内察觉重连；单实例互斥。
  安装/卸载：`relay/install-autostart.ps1` / `relay/uninstall-autostart.ps1`。
- 实测：杀掉隧道 ssh 进程 → 约 4 s 内自动重连，公网 `/api/ping` 恢复 200。

阿里云：只需要 nginx（常驻）+ 现有 sshd；无新增常驻服务。

## 安全（公网暴露，重要）

- 两层验证：6 位访问码单独不再够用，必须同时持有 32 位随机长密钥 K；桥对每 IP 的失败尝试限速（10 次/5 分钟 → 锁 15 分钟 429），nginx 用 `X-Real-IP` 传真实来源。
- nginx 该站点 `access_log off`（避免含 `t`/`k` 的 URL 落盘）、`server_tokens off`、`X-Robots-Tag: noindex`、`Referrer-Policy: no-referrer`、`Cache-Control: no-store`。
- 隧道专用密钥 `relay/relay_key` 只用于 `claude-relay` 用户：sshd Match `AllowTcpForwarding remote`（禁止 -L、无 TTY、无 agent/X11），authorized_keys `permitlisten="127.0.0.1:8787"` + `command=/usr/sbin/nologin`（不能执行命令），只能把服务器回环 8787 转到家里桥。
- 公网 URL 含两层凭据，不要发到公开场合；如泄露可在 `state.json` 改 `key`（或 `token`）+ 重启桥 + 重新发链接。
- 桥本身可读会话、发送消息、操作桌面，公网暴露风险由上述令牌强度 + 限速 + HTTPS 承担；不用时可随时回滚（见下）。

## 常用运维命令

    # 阿里云（运维 SSH 私钥，自行准备，不在仓库中）
    ssh -i <运维私钥> root@<SERVER_IP>
    ss -tlnp | grep 8787                 # 应见 sshd 监听 127.0.0.1:8787
    curl -s http://127.0.0.1:8787/api/ping
    systemctl list-units 'hs-relay-*' headscale --all   # 已停用（inactive/disabled）
    systemctl status nginx

    # 家里 PC
    tail -f relay/relay.log              # 隧道守护日志
    powershell -ExecutionPolicy Bypass -File relay/uninstall-autostart.ps1  # 停隧道并取消自启
    powershell -ExecutionPolicy Bypass -File relay/install-autostart.ps1    # 重新安装隧道自启

## 回滚

- 撤销公网反代：服务器上 `rm /etc/nginx/sites-enabled/zz-claude-relay && nginx -t && systemctl reload nginx`（配置仍在 `/etc/nginx/sites-available/claude-relay`，恢复用 `ln -sfn`）。
- 停隧道：PC 上 `relay/uninstall-autostart.ps1`。
- 恢复 Headscale/DERP 内网方案（文件都保留着）：
  `systemctl enable --now hs-relay-netns hs-relay-tailscaled hs-relay-socat headscale`；
  `ln -sfn /etc/nginx/sites-available/headscale-relay /etc/nginx/sites-enabled/headscale-relay && systemctl reload nginx`；
  把 `/home/claude-relay/.ssh/authorized_keys` 的 `permitlisten` 改回 `<HEADSCALE_HUB_IP>:8787`，`relay/supervisor.py` 的 `REMOTE_FORWARD` 改回 `<HEADSCALE_HUB_IP>:8787:127.0.0.1:8787` 并重启 supervisor；
  同时回滚公网 8444 站点（它和 Headscale 的 8443 不冲突，可并存）。
- 彻底清理内网方案（不再需要时）：`dpkg -r headscale`、删 `/etc/ssh/sshd_config.d/60-claude-relay.conf` 并 reload ssh、`userdel -r claude-relay`、删 `/var/lib/hs-relay`、删 `/usr/local/sbin/hs-relay-*` 与 `/etc/systemd/system/hs-relay-*`、删 `/etc/nginx/sites-available/headscale-relay`。
- 原有官方 Tailscale（PC 与服务器）全程未动。

## 验证记录（2026-12-31）

公网（家里 PC，无 Tailscale）：
- `https://your-domain.example:8444/api/ping` → `{"ok": true, "name": "claude-desktop-web"}`，TLS 校验通过（ssl_verify_result=0）。
- `/api/sessions`：无认证 401；仅 `X-Token` 401；仅 `X-Key` 401；两层头 200；错 key 401；错 token 401；`?t=` only 401；`?k=` only 401；`?t=…&k=…` 200。
- `GET /?t=<ACCESS_CODE>&k=…` → 200；`/api/transcript` 经公网两层认证 200。
- 8443 不再有 Headscale（现为服务器原有服务，`/health`、`/derp`、`/api/ping` 均非 Headscale/桥响应）；443 的 `/api/ping` 404；公网 8787 超时。
- 隧道进程被杀后约 4 s 自动恢复，公网 ping 回到 200。

历史问题（已修复）：桌面端存在外层壳 RootWebArea 与内层 `app://localhost/epitaxy/...` 两个文档，`uia_helper.ps1` 的 `Get-Root`
原先会取到外层导致 `/api/open`、`/api/send` 报「打开会话失败」；现按名称/URL 过滤内层文档后恢复正常。

## 本机调试网页转发（`/web/<端口>/`，2026-12-31 加入）

- 桥新增：`https://your-domain.example:8444/web/<端口>/?t=<访问码>&k=<长密钥>`（局域网配置则为 `http://<电脑IP>:8787/web/<端口>/?t=…&k=…`），
  经现有隧道转发到家里 PC 的 `127.0.0.1:<端口>`（如 Vite 5173），Vite 无需改绑定地址。
- 首次带 `t/k` 访问通过两层验证后下发两个 HttpOnly cookie：`cdw_wa`（授权签名）与 `cdw_dev=<端口>.<HMAC>`；
  页面后续的绝对路径资源（`/app/...`、`/@vite/client`）与 WebSocket（HMR）凭 cookie 自动路由到同一 dev 端口。
  签名密钥由 `token|key` 派生，改访问码/长密钥后旧 cookie 自动失效。`/api/...` 仍归桥自己；端口限 1024–65535 且不能是 8787。
- nginx 侧：`/etc/nginx/conf.d/00-websocket-map.conf` 定义 `map $http_upgrade $connection_upgrade`，relay 站点改为
  `proxy_set_header Upgrade $http_upgrade; proxy_set_header Connection $connection_upgrade;`（此前 WebSocket 经 nginx 返回 200）。
- 鸿蒙 App 设置页新增「调试网页」：端口输入（默认 5173）+「打开调试网页」按钮，按当前配置的服务器地址拼接
  `<base>/web/<port>/?t=…&k=…`。最初交给系统浏览器打开，后改为 App 内置 ArkWeb 调试页（见下一节）。
- 会话消息里的本地链接直接点：App（ChatView/Md.ets）与网页版（web/index.html 的 devLink）会把
  `http://localhost:<端口>/...`、`http://127.0.0.1:<端口>/...`、`devweb://<端口>/...` 改写为 `<当前服务器地址>/web/<端口>/...?t=…&k=…`；
  App 内进入内置调试页，网页版在浏览器打开；`localhost:8787` 改写为 `<当前服务器地址>/...`；其它 http(s) 链接原样打开。
- 2026-12-31 验证：本地与公网 curl 全流程（302→cookie→绝对路径资源→POST→401/400/502 边界）通过；公网 WebSocket 101 握手+回显通过；
  手机 App 点击按钮后系统浏览器经 `your-domain.example:8444` 打开测试页并加载绝对路径 JS 成功；同服务器原有站点（其它 Host）不受影响。

## 调试页 API 转发 + App 内置 ArkWeb（2027-01-01 加入）

- 问题：开发页（例如 base 为 `/app/` 的前端项目，`/api` 由 Vite 代理到本机后端端口）的 API 请求是**同源相对路径 `/api/...`**，
  会被桥自己的 `/api/*` 截走（401）；且目标端口没起服务时只看到原始 JSON。
- 桥修复：`/api/...` 请求若带有效 dev cookie（`cdw_dev`）且**不带**桥凭据（`X-Token`/`X-Key` 头或同时含 `t`、`k` 查询参数）
  → 转发到 dev 端口（Vite 再代理后端）；带桥凭据 → 仍走桥 API。GET/POST/HEAD 均适用。502 时浏览器（Accept 含 text/html）返回友好中文提示页。
- App：新增 `components/DevWebView.ets` —— 用鸿蒙 ArkWeb `Web` 组件承载调试页（不再跳系统浏览器）；入口
  `<Api.base>/web/<port>/?t=…&k=…`；`runJavaScriptOnDocumentStart` 注入脚本改写页面发出的 `fetch`/`XMLHttpRequest.open`/`WebSocket`/`EventSource`/`sendBeacon`：
  同源路径（含 `/api/...`）→ `<origin>/web/<port>/<path>?t=…&k=…`，`localhost|127.0.0.1|0.0.0.0|[::1]:<其它端口>` → `<origin>/web/<其它端口>/…`（8787 例外），
  WebSocket 同规则并改用 ws/wss。非 JS 资源（script/link/css 相对路径）继续靠 cookie 路由。
- 聊天里的 localhost/devweb/`/web/<端口>` 链接和设置页「打开调试网页」按钮都进入 App 内置 DevWebView（返回键回聊天/设置）。
- 2027-01-01 验证：用一个真实 Vite 项目（`npm run dev`，5173，base `/app/`，`/api` 代理到本机 5088 后端）且后端未启动：
  App 内置 ArkWeb 页面正常渲染出页面界面；`/web/5173/api/...` 等接口请求经桥到达 Vite（Vite 日志显示代理到后端 ECONNREFUSED → 500，属预期）；
  HMR WebSocket 亦经桥连到 Vite；聊天点 `http://localhost:4173/` 进入内置调试页并显示友好 502 提示（该端口未起服务）。测试用 Vite 已停止。

## SSE 实时推送经 nginx 8444（2027-01-01 加入）

- 桥新增 `GET /api/events`（SSE，`text/event-stream`，HTTP/1.1 chunked 长连接）推送指定会话的 transcript 增量与会话列表/状态变化；网页版与鸿蒙 App 均为「SSE 推送 + 断线/不可用时自动回退轮询」。
- **nginx 现有配置无需改动**：`proxy_http_version 1.1`、`proxy_buffering off`、`proxy_cache off`、`proxy_read_timeout 300s` 已满足 SSE。桥每 10s 发送 `: hb` 注释心跳，连接不会触发 300s 读超时；`proxy_set_header Connection $connection_upgrade`（无 Upgrade 头时传 `close`）不影响 chunked 流式响应；`listen 8444 ssl http2` 下网页 EventSource（TLS + HTTP/1.1 或 HTTP/2）与 App `http.requestInStream`（HTTP/1.1）均正常。
- 鉴权：EventSource / 流式请求无法带自定义请求头，凭据走查询参数 `?t=<访问码>&k=<长密钥>`（与图片/调试页一致），同样受两层验证与每 IP 失败限速（5 分钟 10 次 → 锁 15 分钟 429）；桥对 `/api/events` 的访问日志脱敏（不记录查询串）；并发订阅限制单 IP 8 个 / 全局 64 个（超限 429/503）。
- 事件带 `id: <epoch>-<seq>` 与 `seq/start/total` 偏移；断线（隧道抖动、App 切后台/杀进程）后客户端自动重连，并通过 `/api/transcript?after=`（会话）/ `/api/sessions`（列表）补齐；推送失败时自动回退到原有 900ms / 5s 轮询。
- 2027-01-01 验证：本地 `curl -N` 与公网 `https://your-domain.example:8444/api/events?t=…&k=…` 均收到 `hello` / `transcript` / `sessions` 事件（无认证/错 key 401）；手机 App（配置为公网 8444 地址）订阅后桥日志出现 `sse open ... peer=<真实客户端 IP>`（经 `X-Real-IP`），会话生成中收到 `push event=transcript`（JSONL 落盘到手机收到事件约 0.1~0.3s），心跳保活跨 300s 正常；重装/切前后台断开后自动重连并 `after=` 补齐。

## 文件清单

家里 PC `<项目目录>\relay\`：
- `supervisor.py` / `run-relay.vbs` / `install-autostart.ps1` / `uninstall-autostart.ps1`：隧道守护与自启
- `config.example.json`：隧道配置模板（复制为 `config.json` 填 `host` 等；`config.json` 不入库）
- **不入库（本地自行生成/保管）**：`config.json`、`relay_key` / `relay_key.pub`（隧道专用密钥）、`known_hosts`（服务器主机指纹）、
  `ems_deploy`（运维部署私钥）、`*.log`、`__pycache__/`；内网方案保留文件（`headscale-config.yaml`、`nginx-headscale-8443.conf`、`server/`）也仅本地保留
- `nginx-claude-relay.conf`（服务器 `/etc/nginx/sites-available/claude-relay`，已启用；旧版备份 `claude-relay.bak-20261231`）
- `nginx-websocket-map.conf`（服务器 `/etc/nginx/conf.d/00-websocket-map.conf`，WebSocket Upgrade 支持）
- `sshd-60-claude-relay.conf`（服务器 `/etc/ssh/sshd_config.d/60-claude-relay.conf`）

桥侧（不在本目录）：`bridge.py` 两层验证 + 限速；`state.json`（格式见 `state.example.json`，真实文件不入库）；`web/index.html` 适配。
