# 放行 Claude 桌面 Web 桥的入站端口（TCP 8787），手机才能连上。
# 需要管理员权限：脚本会自动弹出 UAC 提权窗口，点"是"即可。
# 用法:  右键 -> 使用 PowerShell 运行，或:  powershell -ExecutionPolicy Bypass -File allow-firewall.ps1
param(
    [string]$Profiles = "Private,Public",
    [int]$Port = 8787
)
$ruleName = "Claude Desktop Web Bridge (TCP $Port)"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "正在请求管理员权限（请在 UAC 弹窗中点“是”）..."
    Start-Process powershell.exe -Verb RunAs -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"", "-Profiles", $Profiles, "-Port", "$Port")
    exit
}
Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -Profile $Profiles -Description "Phone web control of Claude Desktop on LAN (token protected)" | Out-Null
Write-Host ""
Write-Host "已添加防火墙规则: $ruleName  (端口 $Port, 配置文件 $Profiles)"
Write-Host "如只想在家用专用网络生效，可在 Windows 设置中把该 Wi-Fi 改为“专用网络”，然后重新运行并指定 -Profiles Private"
Start-Sleep -Seconds 4
