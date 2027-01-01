#Requires -Version 5.1
<#
.SYNOPSIS
    在另一台电脑上导入 Export-CursorSchemes.ps1 导出的鼠标指针方案，并立即生效。

.DESCRIPTION
    导入 cursors.reg 后，把注册表里所有指向 C:\Windows\... 的指针路径改写到导出目录下的 Windows\...，
    这样指针文件不必塞进系统目录。然后逐个校验 .cur/.ani 是否存在，最后调用
    SystemParametersInfo(SPI_SETCURSORS) 让改动立刻生效，不必注销。

.PARAMETER SourceDir
    导出目录（含 cursors.reg 与 Windows 子目录），默认 .\CursorSchemes-Export。

.PARAMETER InPlace
    不改写路径，直接把文件放进 C:\Windows 对应位置后再导入（需要管理员权限）。

.PARAMETER DryRun
    只检查与预览，不写注册表。

.EXAMPLE
    .\Import-CursorSchemes.ps1 -SourceDir 'D:\CursorSchemes-Export'

.NOTES
    只修改 HKCU\Control Panel\Cursors，不影响其它用户；「恢复」用 Windows 设置里的指针方案即可切回默认。
#>
[CmdletBinding()]
param(
    [string]$SourceDir = (Join-Path (Get-Location) 'CursorSchemes-Export'),
    [switch]$InPlace,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$WindowsDir = $env:WINDIR

if (-not (Test-Path -LiteralPath $SourceDir)) { throw "导出目录不存在：$SourceDir" }
$SourceDir = (Resolve-Path -LiteralPath $SourceDir).Path
$regFile = Join-Path $SourceDir 'cursors.reg'
$filesRoot = Join-Path $SourceDir 'Windows'

if (-not (Test-Path -LiteralPath $regFile)) { throw "缺少 cursors.reg：$regFile" }
if (-not $InPlace -and -not (Test-Path -LiteralPath $filesRoot)) { throw "缺少 Windows 子目录：$filesRoot" }

$logPath = Join-Path $SourceDir 'import-log.txt'
function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    if (-not $DryRun) { Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8 }
    Write-Host $line
}

$map = @{}
$mapFile = Join-Path $SourceDir 'files-index.json'
if (-not $InPlace -and (Test-Path -LiteralPath $mapFile)) {
    foreach ($entry in (Get-Content -LiteralPath $mapFile -Raw -Encoding UTF8 | ConvertFrom-Json)) {
        if ($entry.Original -and $entry.Exported) { $map[$entry.Original] = $entry.Exported }
    }
}

function Convert-CursorPath {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $Value }
    if ($InPlace) { return $Value }

    # 优先按导出索引精确还原（覆盖自定义目录、以前迁移过的路径）
    if ($map.ContainsKey($Value)) { return (Join-Path $SourceDir $map[$Value]) }

    # 回退：C:\Windows\X 与 %SystemRoot%\X 改写到 SourceDir\Windows\X
    $pattern = '^(?:%SystemRoot%|' + [regex]::Escape($WindowsDir) + ')\\(.+)$'
    if ($Value -match $pattern) {
        return (Join-Path $filesRoot $Matches[1])
    }
    return $Value
}

try {
    Write-Log "导入注册表：$regFile"
    if ($DryRun) {
        Write-Log '[DryRun] 将执行 reg import'
    } else {
        & reg.exe import $regFile | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "reg import 失败：$LASTEXITCODE" }
        Write-Log '注册表导入完成'
    }

    $keys = @('HKCU:\Control Panel\Cursors', 'HKCU:\Control Panel\Cursors\Schemes')
    $changed = 0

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

            $parts = $raw -split '[,;]'
            $newParts = @($parts | ForEach-Object {
                $t = $_.Trim()
                if ($t -match '\.(cur|ani)$') { Convert-CursorPath -Value $t } else { $t }
            })

            # 恢复用逗号连接（Windows 内部就是逗号分隔）
            $newValue = ($newParts -join ',').Trim(',')
            if ($newValue -ne $raw) {
                $changed++
                if ($DryRun) {
                    Write-Log "[DryRun] 改写 $valueName"
                } else {
                    Set-ItemProperty -LiteralPath $keyPath -Name $valueName -Value $newValue -Type String
                }
            }
        }
    }
    Write-Log "改写的注册表值：$changed 个"

    # 校验所有引用的文件
    $missing = New-Object System.Collections.Generic.HashSet[string] ([StringComparer]::OrdinalIgnoreCase)
    $checked = 0
    foreach ($keyPath in $keys) {
        if (-not (Test-Path -LiteralPath $keyPath)) { continue }
        foreach ($property in (Get-ItemProperty -LiteralPath $keyPath).PSObject.Properties) {
            if ($property.Name -like 'PS*' -or $property.Value -isnot [string]) { continue }
            foreach ($token in ($property.Value -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '\.(cur|ani)$' })) {
                $expanded = [Environment]::ExpandEnvironmentVariables($token)
                $checked++
                if (-not (Test-Path -LiteralPath $expanded)) { [void]$missing.Add($expanded) }
            }
        }
    }
    Write-Log "检查 $checked 处引用，缺失 $($missing.Count) 个"
    foreach ($m in ($missing | Sort-Object)) { Write-Log "MISSING：$m" }

    if ($DryRun) {
        Write-Log '[DryRun] 将调用 SPI_SETCURSORS 立即应用'
        return
    }

    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CursorRefresh {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SystemParametersInfo(uint uiAction, uint uiParam, IntPtr pvParam, uint fWinIni);
}
'@

    if (-not [CursorRefresh]::SystemParametersInfo(0x0057, 0, [IntPtr]::Zero, 0x03)) {
        throw "SystemParametersInfo(SPI_SETCURSORS) 失败：$([Runtime.InteropServices.Marshal]::GetLastWin32Error())"
    }

    $current = Get-ItemProperty -LiteralPath 'HKCU:\Control Panel\Cursors'
    Write-Log "当前方案：$($current.'(default)')"
    Write-Log 'IMPORT_OK：指针已切换，可在「设置 → 鼠标 → 其他鼠标选项 → 指针」里继续切换其它方案。'
} catch {
    Write-Log "IMPORT_FAILED：$($_.Exception.Message)"
    throw
}
