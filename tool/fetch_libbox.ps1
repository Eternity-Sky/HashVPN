# Fetches the pinned libbox Android library (sing-box in-process core).
# Version pinned — matches sing-box 1.14.x line. NEVER fetches "latest".
# Usage: powershell -File tool/fetch_libbox.ps1
param(
  [string]$Version = "1.14.7"
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$destDir = "$repoRoot\apps\flutter\android\app\libs"
$aarPath = "$destDir\libbox.aar"
$url = "https://gh-proxy.com/https://github.com/singbox-android/libbox/releases/download/$Version/libbox.aar"
$fallback = "https://github.com/singbox-android/libbox/releases/download/$Version/libbox.aar"

Write-Host "libbox $Version (android)"
Write-Host "url: $url"

New-Item -ItemType Directory -Force $destDir | Out-Null
try {
  Invoke-WebRequest -Uri $url -OutFile $aarPath -UseBasicParsing
} catch {
  Write-Host "gh-proxy failed, trying github.com directly..."
  Invoke-WebRequest -Uri $fallback -OutFile $aarPath -UseBasicParsing
}
Write-Host "saved: $aarPath ($([math]::Round((Get-Item $aarPath).Length / 1MB, 1)) MB)"
