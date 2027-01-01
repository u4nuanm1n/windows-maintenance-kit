#Requires -Version 5.1
<#
.SYNOPSIS
    把一个大目录整体搬到另一个盘，并在原位置留下目录联接（Junction），让程序仍按老路径读写。

.DESCRIPTION
    典型场景：iTunes 备份、微信/QQ 缓存、Steam 库、Adobe 缓存把 C 盘吃满，但软件的路径是写死的。
    做法是：robocopy 逐文件复制 → 核对文件数与字节数 → 把原目录改名留作备份 → 在原路径建立
    目录联接指向新位置。程序看到的仍是原路径，实际数据落在新盘。

    Junction 不需要管理员权限，也不改变盘符映射；但只在本机有效（不是符号链接，不跨网络共享）。

.PARAMETER Source
    现有目录，例如 C:\Users\你\AppData\Roaming\Apple Computer\MobileSync\Backup

.PARAMETER Target
    新位置，例如 D:\iPhoneBackup

.PARAMETER DryRun
    只做检查与体积核算，不动文件。

.PARAMETER DeleteBackup
    迁移并核对通过后，直接删除改名留下的旧目录（默认保留，等你确认程序正常后自己删）。

.EXAMPLE
    .\Move-FolderWithJunction.ps1 -Source 'C:\Users\你\AppData\Roaming\Apple Computer\MobileSync\Backup' -Target 'D:\iPhoneBackup'

.NOTES
    复制期间请关闭正在使用该目录的程序（iTunes、微信等），否则会有文件被占用而复制失败。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Source,
    [Parameter(Mandatory = $true)][string]$Target,
    [switch]$DryRun,
    [switch]$DeleteBackup
)

$ErrorActionPreference = 'Stop'

function Get-DirStats {
    param([string]$Path)
    $files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue)
    $sum = ($files | Measure-Object Length -Sum).Sum
    if (-not $sum) { $sum = 0 }
    return [pscustomobject]@{ Count = $files.Count; Bytes = $sum }
}

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f ($Bytes / 1KB)
}

$Source = (Resolve-Path -LiteralPath $Source).Path.TrimEnd('\')
if (-not (Test-Path -LiteralPath $Source -PathType Container)) { throw "不是目录：$Source" }

$SourceItem = Get-Item -LiteralPath $Source -Force
if ($SourceItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
    throw "$Source 已经是联接/符号链接了，不需要再迁移。"
}

if (Test-Path -LiteralPath $Target) { throw "$Target 已存在，请换一个空路径，避免覆盖已有数据。" }

$TargetParent = Split-Path -Parent $Target
if (-not (Test-Path -LiteralPath $TargetParent)) {
    if ($DryRun) { Write-Host "[DryRun] 将创建上级目录 $TargetParent" }
    else { New-Item -ItemType Directory -Path $TargetParent -Force | Out-Null }
}

$stats = Get-DirStats -Path $Source
Write-Host ("源目录：{0}" -f $Source)
Write-Host ("文件数：{0}，合计：{1}" -f $stats.Count, (Format-Size $stats.Bytes))

$driveLetter = (Split-Path -Qualifier $Target).TrimEnd(':')
$free = (Get-PSDrive -Name $driveLetter).Free
Write-Host ("目标盘剩余：{0}" -f (Format-Size $free))
if ($free -lt ($stats.Bytes * 1.05)) {
    throw ("目标盘空间不足：需要约 {0}，剩余 {1}" -f (Format-Size ($stats.Bytes * 1.05)), (Format-Size $free))
}

if ($DryRun) {
    Write-Host "[DryRun] 将 robocopy 复制到 $Target"
    Write-Host "[DryRun] 将把 $Source 改名备份，并在原路径建立指向 $Target 的目录联接"
    return
}

Write-Host '--- 第 1 步：复制 ---'
& robocopy.exe $Source $Target /E /COPY:DAT /DCOPY:DAT /R:1 /W:1 /NFL /NDL /NJH /NP
$rc = $LASTEXITCODE
if ($rc -ge 8) { throw "robocopy 失败，退出码 $rc。目标目录可能不完整，源目录未改动。" }
Write-Host "robocopy 退出码 $rc（0=无变化，1=已复制，2=有额外文件，3=两者都有，均属正常）"

Write-Host '--- 第 2 步：核对 ---'
$targetStats = Get-DirStats -Path $Target
Write-Host ("目标：文件数 {0}，合计 {1}" -f $targetStats.Count, (Format-Size $targetStats.Bytes))
if ($targetStats.Count -ne $stats.Count -or $targetStats.Bytes -ne $stats.Bytes) {
    throw ("核对不一致：源 {0} 个/{1}，目标 {2} 个/{3}。源目录保持原样，请检查是否有文件被占用。" -f `
        $stats.Count, $stats.Bytes, $targetStats.Count, $targetStats.Bytes)
}
Write-Host '核对通过。'

Write-Host '--- 第 3 步：改名并建立目录联接 ---'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backup = "$Source.moved-$stamp"
Rename-Item -LiteralPath $Source -NewName (Split-Path -Leaf $backup)

try {
    New-Item -ItemType Junction -Path $Source -Target $Target | Out-Null
} catch {
    Write-Host "建立联接失败：$($_.Exception.Message)，正在回滚目录名。"
    Rename-Item -LiteralPath $backup -NewName (Split-Path -Leaf $Source)
    throw
}

$link = Get-Item -LiteralPath $Source -Force
if (-not ($link.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw '联接建立后校验失败。' }

$linkStats = Get-DirStats -Path $Source
Write-Host ("联接生效：{0} → {1}，可见 {2} 个文件 / {3}" -f $Source, $Target, $linkStats.Count, (Format-Size $linkStats.Bytes))
if ($linkStats.Count -ne $stats.Count) { Write-Host 'WARN 通过联接看到的文件数与源不一致，请人工确认。' }

Write-Host ''
Write-Host ("迁移完成。原数据备份在：{0}" -f $backup)
if ($DeleteBackup) {
    Write-Host "-DeleteBackup 已指定，正在删除备份目录。"
    Remove-Item -LiteralPath $backup -Recurse -Force
    Write-Host '备份已删除。'
} else {
    Write-Host '请先启动对应程序确认一切正常（数据能读写、能自动备份），确认后再手动删除上面这个 .moved- 目录。'
}
