#Requires -Version 5.1
<#
.SYNOPSIS
    导出一台电脑上的全部鼠标指针方案（注册表 + .cur/.ani 文件），做成可搬到另一台电脑的文件夹。

.DESCRIPTION
    鼠标指针方案只在 HKCU\Control Panel\Cursors 里存路径，文件散落在 C:\Windows\Cursors、DotClick、
    paragon_* 等目录里，直接拷注册表到另一台机器会指向不存在的文件。本脚本把注册表导出成 cursors.reg，
    同时把被引用的指针文件按相对路径复制到 <输出目录>\Windows\...，并生成清单，方便另一台机器用
    Import-CursorSchemes.ps1 一键导入。

.PARAMETER OutputDir
    输出目录，默认 .\CursorSchemes-Export。

.EXAMPLE
    .\Export-CursorSchemes.ps1 -OutputDir 'D:\CursorSchemes-Export'

.NOTES
    只读注册表，不修改任何系统设置。
#>
[CmdletBinding()]
param(
    [string]$OutputDir = (Join-Path (Get-Location) 'CursorSchemes-Export')
)

$ErrorActionPreference = 'Stop'
$WindowsDir = $env:WINDIR

if (-not (Test-Path -LiteralPath $OutputDir)) { New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null }
$OutputDir = (Resolve-Path -LiteralPath $OutputDir).Path
$filesRoot = Join-Path $OutputDir 'Windows'
if (-not (Test-Path -LiteralPath $filesRoot)) { New-Item -ItemType Directory -Path $filesRoot -Force | Out-Null }

Write-Host "导出到：$OutputDir"

# 1. 注册表导出
$regFile = Join-Path $OutputDir 'cursors.reg'
& reg.exe export 'HKCU\Control Panel\Cursors' $regFile /y | Out-Null
if ($LASTEXITCODE -ne 0) { throw "reg export 失败：$LASTEXITCODE" }
Write-Host "注册表已导出：$regFile"

# 2. 收集所有被引用的指针文件
$keys = @('HKCU:\Control Panel\Cursors', 'HKCU:\Control Panel\Cursors\Schemes')
$paths = New-Object System.Collections.Generic.HashSet[string] ([StringComparer]::OrdinalIgnoreCase)

foreach ($keyPath in $keys) {
    if (-not (Test-Path -LiteralPath $keyPath)) { continue }
    $item = Get-Item -LiteralPath $keyPath
    foreach ($valueName in $item.GetValueNames()) {
        if ([string]::IsNullOrEmpty($valueName)) { continue }
        $kind = $item.GetValueKind($valueName)
        if ($kind -ne [Microsoft.Win32.RegistryValueKind]::String -and
            $kind -ne [Microsoft.Win32.RegistryValueKind]::ExpandString) { continue }

        $raw = $item.GetValue($valueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($raw -isnot [string]) { continue }

        foreach ($token in ($raw -split '[,;]')) {
            $t = $token.Trim()
            if ($t -match '\.(cur|ani)$') { [void]$paths.Add($t) }
        }
    }
}

Write-Host "引用到的指针文件：$($paths.Count) 个"

# 3. 复制文件并生成清单
$manifest = New-Object System.Collections.Generic.List[object]
$map = @{}
$copied = 0
$missing = New-Object System.Collections.Generic.List[string]

foreach ($raw in ($paths | Sort-Object)) {
    $expanded = [Environment]::ExpandEnvironmentVariables($raw)
    $exists = Test-Path -LiteralPath $expanded
    $relative = $null

    if ($exists) {
        $full = (Resolve-Path -LiteralPath $expanded).Path
        if ($full.StartsWith($WindowsDir, [StringComparison]::OrdinalIgnoreCase)) {
            # 系统目录下的，按相对路径还原
            $relative = Join-Path 'Windows' ($full.Substring($WindowsDir.Length).TrimStart('\'))
        } else {
            # 系统目录之外的（自定义路径、以前迁移过的目录），放 External 并用短哈希避免同名冲突
            $leaf = Split-Path -Leaf $full
            $suffix = ([BitConverter]::ToString(
                [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($full.ToLowerInvariant()))
            ) -replace '-', '').Substring(0, 8)
            $relative = Join-Path 'External' ("$suffix-$leaf")
        }

        $dest = Join-Path $OutputDir $relative
        $destDir = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
        Copy-Item -LiteralPath $full -Destination $dest -Force
        $map[$raw] = $relative
        $copied++
    } else {
        $missing.Add($raw)
    }

    $manifest.Add([pscustomobject]@{
        Original = $raw
        Expanded = $expanded
        Exported = if ($relative) { $relative } else { '' }
        Exists   = $exists
    })
}

$manifest | Export-Csv -LiteralPath (Join-Path $OutputDir 'cursor-files.csv') -NoTypeInformation -Encoding UTF8
# 原路径 → 导出相对路径 的精确映射，导入时按表还原，避免路径改写猜错
($map.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Original = $_.Key; Exported = $_.Value } }) |
    ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $OutputDir 'files-index.json') -Encoding UTF8

# 4. 统计方案数量
$schemeCount = 0
$schemeKey = 'HKCU:\Control Panel\Cursors\Schemes'
if (Test-Path -LiteralPath $schemeKey) {
    $schemeCount = @((Get-ItemProperty -LiteralPath $schemeKey).PSObject.Properties |
        Where-Object { $_.Name -notlike 'PS*' }).Count
}

@"
导出时间：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
来源主机：$env:COMPUTERNAME
方案数量：$schemeCount
指针文件：$($paths.Count) 个引用，成功复制 $copied 个，缺失 $($missing.Count) 个
"@ | Set-Content -LiteralPath (Join-Path $OutputDir 'export-info.txt') -Encoding UTF8

Write-Host "指针文件已复制：$copied 个"
if ($missing.Count -gt 0) {
    Write-Host "缺失 $($missing.Count) 个（注册表里引用了但文件不存在，导入后这些角色会回退到系统默认）："
    $missing | ForEach-Object { Write-Host "  MISSING $_" }
}
Write-Host "完成。方案数 $schemeCount，清单：$(Join-Path $OutputDir 'cursor-files.csv')"
