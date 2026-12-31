# 启用 Tailscale Serve 后运行本脚本：把本机 8787 端口的 Web 桥暴露成 HTTPS 地址
# 首次使用前，请先在浏览器打开 tailscale serve 提示的启用链接（login.tailscale.com/f/serve...）点一下启用
$ts = "C:\Program Files\Tailscale\tailscale.exe"
if (-not (Test-Path $ts)) { Write-Host "未找到 tailscale.exe"; exit 1 }
& $ts serve --bg 8787
if ($LASTEXITCODE -ne 0) {
    Write-Host "如提示 Serve is not enabled，请按提示链接在浏览器里启用一次后再运行本脚本"
    exit $LASTEXITCODE
}
$json = & $ts status --json | ConvertFrom-Json
$dns = $json.Self.DNSName.TrimEnd('.')
Write-Host ""
try {
    $st = Get-Content (Join-Path $PSScriptRoot "state.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    $tok = $st.token; $key = $st.key
} catch { $tok = "<访问码>"; $key = "<长密钥>" }
Write-Host "HTTPS 地址（手机打开，可安装为 PWA 并使用系统通知）:"
Write-Host "  https://$dns/?t=$tok&k=$key"
Write-Host "本机测试:"
Write-Host "  https://$dns/api/ping"
