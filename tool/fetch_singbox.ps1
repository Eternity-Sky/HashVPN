# Fetches the pinned sing-box core binaries.
# Versions are pinned in versions/*.txt — this script NEVER fetches "latest".
# Usage: powershell -File tool/fetch_singbox.ps1 [-Mirror <prefix>]
#   -Mirror defaults to https://gh.ddlc.top/ (GitHub release mirror).
param(
  [string]$Mirror = "https://gh.ddlc.top/"
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot

# Pinned release + expected SHA256 (windows-amd64 zip, verified
# 2026-12-12 against the release page digest).
$version   = (Get-Content "$repoRoot\versions\sing-box.txt" -Raw).Trim()
$asset     = "sing-box-$($version.TrimStart('v'))-windows-amd64.zip"
$sha256    = "51fe912f6b357aca1863a747e9e521603c922fdc1557eecbef5f1271186c76f1"
$release   = "https://github.com/SagerNet/sing-box/releases/tag/$version"
$url       = "$Mirror" + "https://github.com/SagerNet/sing-box/releases/download/$version/$asset"
$destDir   = "$repoRoot\vendor\sing-box"
$zipPath   = "$env:TEMP\$asset"

Write-Host "sing-box $version (windows-amd64)"
Write-Host "release: $release"
Write-Host "url:     $url"

Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing
$hash = (Get-FileHash $zipPath -Algorithm SHA256).Hash.ToLower()
if ($hash -ne $sha256) {
  Remove-Item $zipPath -Force
  throw "SHA256 mismatch!`n  expected: $sha256`n  actual:   $hash"
}
Write-Host "SHA256 verified: $hash"

New-Item -ItemType Directory -Force $destDir | Out-Null
tar -xf $zipPath -C $destDir
$inner = Get-ChildItem $destDir -Directory | Select-Object -First 1
if ($inner) {
  Move-Item "$($inner.FullName)\*" $destDir -Force
  Remove-Item $inner.FullName
}
Write-Host "installed to $destDir"
& "$destDir\sing-box.exe" version | Select-Object -First 2
