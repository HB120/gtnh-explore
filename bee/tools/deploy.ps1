# 把程序复制进单人存档里 OC 电脑的硬盘
#
# 用法（在 PowerShell 里）：
#   .\deploy.ps1 -Saves "D:\PrismLauncher\instances\GTNH\.minecraft\saves" -World "我的世界"
#
# 前提：在游戏里的 OC 电脑上先执行过一次
#   echo bee > /home/.bee-disk
# 脚本靠这个标记文件找到对应的硬盘文件夹。
#
# 默认不会覆盖你改过的 /home/bee/config.lua 和 /home/bee/conditions.lua；
# 加 -OverwriteConfig 才会覆盖 config.lua。
param(
  [Parameter(Mandatory = $true)][string]$Saves,
  [Parameter(Mandatory = $true)][string]$World,
  [switch]$OverwriteConfig
)
$ErrorActionPreference = "Stop"

$src = Join-Path $PSScriptRoot "..\home"
$ocDir = Join-Path (Join-Path $Saves $World) "opencomputers"
if (-not (Test-Path $ocDir)) {
  throw "找不到 $ocDir 。请确认存档名正确，并且 OC 电脑已经装好 OpenOS、开过机。"
}

$markers = Get-ChildItem -Path $ocDir -Directory | Where-Object {
  Test-Path (Join-Path $_.FullName "home\.bee-disk")
}
if ($markers.Count -eq 0) {
  throw "没找到标记文件。请在游戏里的 OC 电脑上执行： echo bee > /home/.bee-disk"
}
if ($markers.Count -gt 1) {
  throw "找到多个带标记的硬盘：$($markers.Name -join ', ')。请删掉多余的 /home/.bee-disk"
}
$disk = $markers[0].FullName
$home_ = Join-Path $disk "home"
Write-Host "目标硬盘：$disk"

# 程序文件（总是覆盖）
New-Item -ItemType Directory -Force -Path (Join-Path $home_ "bin") | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $home_ "lib\bee") | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $home_ "bee\data") | Out-Null
Copy-Item -Force (Join-Path $src "bin\bee.lua") (Join-Path $home_ "bin\bee.lua")
Copy-Item -Force (Join-Path $src "lib\bee\*.lua") (Join-Path $home_ "lib\bee\")

# 配置文件（默认不覆盖）
$cfgDst = Join-Path $home_ "bee\config.lua"
if ($OverwriteConfig -or -not (Test-Path $cfgDst)) {
  Copy-Item -Force (Join-Path $src "bee\config.lua") $cfgDst
  Write-Host "已写入 config.lua"
} else {
  Write-Host "保留已有的 config.lua（要覆盖请加 -OverwriteConfig）"
}

Write-Host "完成。回到游戏，在 OC 电脑上运行： bee scan"
