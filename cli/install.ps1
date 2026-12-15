# MyNet Agent (CLI Edition) 安装脚本 — Windows PowerShell
#
# 用法（管理员 PowerShell）：
#   .\install.ps1
#   .\install.ps1 -Prefix "C:\Program Files\MyNet" -HomeDir "C:\ProgramData\MyNet"
#   .\install.ps1 -NoService
#   .\install.ps1 -Uninstall

param(
    [string]$Prefix = "C:\Program Files\MyNet",
    [string]$HomeDir = "C:\ProgramData\MyNet",
    [string]$Gateways = "wss://gw.mynet.club/v1/node/connect",
    [switch]$NoService,
    [switch]$Uninstall
)

$ErrorActionPreference = "Stop"

# 管理员权限检查
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Error "请右键以「管理员身份运行」PowerShell 后再执行本脚本。"
    exit 1
}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$BinDst = Join-Path $Prefix "bin"

function Add-MachinePath([string]$Dir) {
    $current = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $parts = @()
    if ($current) { $parts = $current -split ";" }
    if ($parts -notcontains $Dir) {
        $newPath = if ($current) { "$current;$Dir" } else { $Dir }
        [Environment]::SetEnvironmentVariable("Path", $newPath, "Machine")
    }
}

function Remove-MachinePath([string]$Dir) {
    $current = [Environment]::GetEnvironmentVariable("Path", "Machine")
    if (-not $current) { return }
    $newPath = (($current -split ";") | Where-Object { $_ -and $_ -ne $Dir }) -join ";"
    [Environment]::SetEnvironmentVariable("Path", $newPath, "Machine")
}

if ($Uninstall) {
    Write-Host "▸ 卸载 MyNet Agent (CLI)..."
    $mynetExe = Join-Path $BinDst "mynet.exe"
    if (Test-Path $mynetExe) {
        & $mynetExe uninstall --home $HomeDir --keep-bin
    }
    Get-CimInstance Win32_Process |
        Where-Object { $_.ExecutablePath -like "$BinDst\*" } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 500
    foreach ($f in @("mynet.exe", "mynetd.exe", "gnb.exe", "gnb_ctl.exe", "gnb_crypto.exe", "gnb_es.exe", "utcd.exe", "wintun.dll")) {
        $p = Join-Path $BinDst $f
        if (Test-Path $p) { Remove-Item -Force $p }
    }
    Remove-MachinePath $BinDst
    Write-Host "✓ 已卸载二进制与服务（节点配置与密钥保留在 $HomeDir\conf）"
    exit 0
}

$BinSrc = Join-Path $ScriptDir "bin"
if (-not (Test-Path (Join-Path $BinSrc "mynet.exe")) -or -not (Test-Path (Join-Path $BinSrc "mynetd.exe"))) {
    Write-Error "未找到 $BinSrc\mynet.exe 或 mynetd.exe，请在解压后的包目录中执行。"
    exit 1
}

Write-Host "▸ 安装 MyNet Agent (CLI) 到 $BinDst..."

# 停旧服务及占用进程
sc.exe stop mynetd 2>$null | Out-Null
Get-CimInstance Win32_Process |
    Where-Object { $_.ExecutablePath -like "$BinDst\*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Milliseconds 600

New-Item -ItemType Directory -Force -Path $BinDst | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $HomeDir "conf") | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $HomeDir "var") | Out-Null

foreach ($f in @("mynet.exe", "mynetd.exe", "gnb.exe", "gnb_ctl.exe", "gnb_crypto.exe", "gnb_es.exe", "wintun.dll")) {
    $srcFile = Join-Path $BinSrc $f
    if (Test-Path $srcFile) {
        $dstFile = Join-Path $BinDst $f
        Copy-Item -Force $srcFile $dstFile
        Unblock-File -Path $dstFile -ErrorAction SilentlyContinue
    }
}

$sourcesSrc = Join-Path $ScriptDir "SOURCES.txt"
if (Test-Path $sourcesSrc) {
    Copy-Item -Force $sourcesSrc (Join-Path $Prefix "SOURCES.txt")
}

Add-MachinePath $BinDst

if (-not $NoService) {
    Write-Host "▸ 注册并启动 mynetd 服务..."
    & (Join-Path $BinDst "mynet.exe") install `
        --prefix $Prefix `
        --home $HomeDir `
        --gateways $Gateways `
        --gnb-bin (Join-Path $BinDst "gnb.exe")
}

Write-Host ""
Write-Host "✓ MyNet Agent (CLI) 安装完成"
Write-Host "  二进制目录: $BinDst"
Write-Host "  配置目录:   $HomeDir"
Write-Host ""
Write-Host "常用命令（新开终端生效）："
Write-Host "  mynet auth login --email <邮箱> --password-stdin"
Write-Host "  mynet setup --online --tenant <租户> --node-id <节点ID>"
Write-Host "  mynet service status"
