# Removes logon autostart for the Claude Desktop Web relay tunnel and stops it.
$ErrorActionPreference = "SilentlyContinue"
$startup = [Environment]::GetFolderPath("Startup")
$target = Join-Path $startup "ClaudeDesktopWebRelay.vbs"
if (Test-Path $target) { Remove-Item -Force $target; Write-Host "Removed: $target" }
Get-CimInstance Win32_Process | Where-Object {
  $_.CommandLine -match "claude-desktop-web[\\/]+relay[\\/]+supervisor\.py" -or
  ($_.Name -eq "ssh.exe" -and $_.CommandLine -match "relay_key")
} | ForEach-Object { Stop-Process -Id $_.ProcessId -Force; Write-Host "Stopped pid $($_.ProcessId)" }
