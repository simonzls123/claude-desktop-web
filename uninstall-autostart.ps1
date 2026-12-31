# 卸载开机自启（移除"启动"文件夹里的 ClaudeDesktopWebBridge.vbs）
$startup = [Environment]::GetFolderPath("Startup")
$target = Join-Path $startup "ClaudeDesktopWebBridge.vbs"
if (Test-Path $target) {
    Remove-Item $target -Force
    Write-Host "已移除开机自启: $target"
} else {
    Write-Host "没有找到开机自启项: $target"
}
