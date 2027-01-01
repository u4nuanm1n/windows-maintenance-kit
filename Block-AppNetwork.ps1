#Requires -Version 5.1
<#
.SYNOPSIS
    用 Windows Defender 防火墙彻底阻断任意程序的联网（入站 + 出站），并支持一键恢复。

.DESCRIPTION
    适合“某个软件老是偷偷联网/自动更新/上传数据，只想让它彻底断网”的场景：
    按目录递归找出全部 .exe，为每个 exe 建立出站与入站 Block 规则；同时把该目录下原有的入站 Allow 规则禁用并记录，
    恢复时逐条还原。另外注册计划任务，在登录和每天定时重跑一次，把软件升级后新增的 exe 也补上规则。

    规则归属一个独立的组，命名带前缀，恢复时只删本工具建立的东西，不会动系统或其它软件的规则。

.PARAMETER AppPath
    要断网的程序目录，可以给多个。会递归扫描目录下所有 .exe。

.PARAMETER AppName
    给这套规则起的名字，用于规则显示名、计划任务名、数据目录名。默认取第一个目录的文件夹名。

.PARAMETER DataDir
    状态与日志目录。默认 %ProgramData%\AppNetworkBlock\<AppName>。

.PARAMETER Restore
    移除本工具建立的规则、恢复被禁用的原有 Allow 规则、删除计划任务。

.PARAMETER Reapply
    仅补齐新增的 exe（供计划任务调用），不导出防火墙备份、不改计划任务。

.PARAMETER DryRun
    只显示将要做什么，不写防火墙、不建任务。可以不加管理员权限运行。

.PARAMETER NoTask
    不注册登录/每日自动补规则的计划任务。

.EXAMPLE
    .\Block-AppNetwork.ps1 -AppPath 'D:\Kingsoft\WPS Office' -AppName 'WPS Office'

.EXAMPLE
    .\Block-AppNetwork.ps1 -AppName 'WPS Office' -Restore

.NOTES
    需要管理员权限（-DryRun 除外）。恢复后建议重启一次，避免进程内缓存的连接继续存在。
#>
[CmdletBinding()]
param(
    [string[]]$AppPath,
    [string]$AppName,
    [string]$DataDir,
    [switch]$Restore,
    [switch]$Reapply,
    [switch]$DryRun,
    [switch]$NoTask
)

$ErrorActionPreference = 'Stop'
$StateFileName = 'disabled-allow-rules.json'
$PathsFileName = 'app-paths.json'
$RuleGroupPrefix = 'AppNetworkBlock'
$TaskNamePrefix = 'AppNetworkBlock'

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-SafeName {
    param([string]$Name)
    $safe = ($Name -replace '[\\/:*?"<>|\s]+', '-').Trim('-')
    if ([string]::IsNullOrWhiteSpace($safe)) { $safe = 'App' }
    return $safe
}

function Get-ShortHash {
    param([string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([Text.Encoding]::Unicode.GetBytes($Text.ToLowerInvariant()))
    } finally {
        $sha.Dispose()
    }
    return ([BitConverter]::ToString($bytes) -replace '-', '').Substring(0, 12)
}

# ---------------- 初始化 ----------------

# 支持用 "|" 分隔多个目录，方便命令行与 .cmd 启动器传参
if ($AppPath -and $AppPath.Count -eq 1 -and $AppPath[0] -match '\|') {
    $AppPath = @($AppPath[0] -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

if ($Restore -or $Reapply) {
    if ([string]::IsNullOrWhiteSpace($AppName)) {
        throw '恢复或补规则时必须指定 -AppName，例如 -AppName "WPS Office"。'
    }
}

if ($AppPath) {
    $AppPath = @($AppPath | ForEach-Object {
        if (-not (Test-Path -LiteralPath $_)) { throw "目录不存在：$_" }
        (Resolve-Path -LiteralPath $_).Path.TrimEnd('\')
    })
}

if (-not $AppName) {
    if ($AppPath) { $AppName = Split-Path -Leaf $AppPath[0] } else { throw '需要 -AppName。' }
}

$SafeName = Get-SafeName -Name $AppName
if (-not $DataDir) { $DataDir = Join-Path $env:ProgramData ("AppNetworkBlock\$SafeName") }
$StatePath = Join-Path $DataDir $StateFileName
$PathsPath = Join-Path $DataDir $PathsFileName
$LogDir = Join-Path $DataDir 'logs'
$RulePrefix = "AppBlock-$SafeName-"
$RuleGroup = "$RuleGroupPrefix - $AppName"

if (-not (Test-Administrator) -and -not $DryRun) {
    $argLine = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"",
        '-AppName', "`"$AppName`"", '-DataDir', "`"$DataDir`"")
    if ($AppPath) { $argLine += @('-AppPath', "`"$($AppPath -join '|')`"") }
    if ($Restore) { $argLine += '-Restore' }
    if ($Reapply) { $argLine += '-Reapply' }
    if ($NoTask) { $argLine += '-NoTask' }
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -Verb RunAs
    exit
}

foreach ($dir in @($DataDir, $LogDir)) {
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
}

$LogPath = Join-Path $LogDir ("appblock-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))

function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format o), $Message
    if (-not $DryRun) { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 }
    Write-Host $line
}

# ---------------- 原有 Allow 规则 ----------------

function Get-RecordedDisabledRules {
    if (Test-Path -LiteralPath $StatePath) {
        try {
            return @(Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json)
        } catch {
            return @()
        }
    }
    return @()
}

function Disable-ConflictingAllowRules {
    $roots = $script:EffectivePaths
    $disabled = @(Get-RecordedDisabledRules)
    $known = @($disabled | ForEach-Object { $_.Name })

    $rules = Get-NetFirewallRule -Direction Inbound -Action Allow -Enabled True -ErrorAction SilentlyContinue
    foreach ($rule in $rules) {
        $filter = $rule | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue
        $program = if ($filter) { [string]$filter.Program } else { '' }
        if ([string]::IsNullOrWhiteSpace($program)) { continue }

        $hit = $false
        foreach ($root in $roots) {
            if ($program.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { $hit = $true; break }
        }
        if (-not $hit) { continue }

        if ($DryRun) {
            Write-Log "[DryRun] 将禁用原有入站放行规则：$($rule.DisplayName) [$($rule.Name)]"
            continue
        }

        if ($known -notcontains $rule.Name) {
            $disabled += [pscustomobject]@{
                Name        = $rule.Name
                DisplayName = $rule.DisplayName
                Program     = $program
                DisabledAt  = (Get-Date -Format o)
            }
            $known += $rule.Name
        }
        Disable-NetFirewallRule -Name $rule.Name -ErrorAction SilentlyContinue
        Write-Log "已禁用原有入站放行规则：$($rule.DisplayName) [$($rule.Name)]"
    }

    if (-not $DryRun) {
        $disabled | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $StatePath -Encoding UTF8
    }
}

# ---------------- 计划任务 ----------------

function Register-ReapplyTask {
    $scriptPath = $PSCommandPath
    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $command = "`"$powershell`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`" -AppName `"$AppName`" -Reapply"
    $logonTask = "$TaskNamePrefix - $AppName (Logon)"
    $dailyTask = "$TaskNamePrefix - $AppName (Daily)"

    if ($DryRun) {
        Write-Log "[DryRun] 将注册计划任务：$logonTask / $dailyTask"
        return
    }

    foreach ($t in @($logonTask, $dailyTask)) {
        $old = Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
        if ($old) { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue }
    }

    & schtasks.exe /Create /TN $logonTask /TR $command /SC ONLOGON /RL HIGHEST /RU SYSTEM /F | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "创建登录计划任务失败：$LASTEXITCODE" }
    & schtasks.exe /Create /TN $dailyTask /TR $command /SC DAILY /ST 03:17 /RL HIGHEST /RU SYSTEM /F | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "创建每日计划任务失败：$LASTEXITCODE" }

    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 15) `
        -RestartCount 2 -RestartInterval (New-TimeSpan -Minutes 5)

    foreach ($t in @($logonTask, $dailyTask)) {
        Set-ScheduledTask -TaskName $t -Settings $settings | Out-Null
    }
    Write-Log "已注册计划任务：$logonTask；$dailyTask"
}

# ---------------- 主流程 ----------------

function Invoke-Apply {
    $roots = $script:EffectivePaths
    if (-not $roots -or $roots.Count -eq 0) { throw '没有任何有效的程序目录。' }

    if (-not $DryRun) {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $backupFile = Join-Path $DataDir ("firewall-before-{0}-{1}.wfw" -f $SafeName, $stamp)
        & netsh.exe advfirewall export "$backupFile" | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Log "防火墙策略已备份：$backupFile" }
        else { Write-Log "WARN 防火墙导出失败（$LASTEXITCODE），继续执行。" }
        $roots | ConvertTo-Json | Set-Content -LiteralPath $PathsPath -Encoding UTF8
    }

    Write-Log ("程序目录：" + ($roots -join '; '))

    $executables = @()
    foreach ($root in $roots) {
        $executables += Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -ieq '.exe' }
    }
    $executables = @($executables | Sort-Object FullName -Unique)
    Write-Log "找到 $($executables.Count) 个可执行文件。"

    if ($executables.Count -eq 0) { throw '目录下没有 .exe，未做任何修改。' }

    Disable-ConflictingAllowRules

    if ($DryRun) {
        foreach ($exe in $executables) {
            Write-Log "[DryRun] 将阻断：$($exe.FullName)"
        }
        Write-Log "[DryRun] 预计规则数：$($executables.Count * 2)"
        return
    }

    $existing = @(Get-NetFirewallRule -Name "$RulePrefix*" -ErrorAction SilentlyContinue)
    if ($existing.Count -gt 0) {
        Write-Log "清理旧规则 $($existing.Count) 条。"
        $existing | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    }

    $stamp2 = Get-Date -Format 'yyyyMMdd-HHmmss'
    $csvPath = Join-Path $DataDir ("blocked-executables-$stamp2.csv")
    $executables | Select-Object FullName, Length, LastWriteTime,
        @{n = 'ProductVersion'; e = { $_.VersionInfo.ProductVersion }},
        @{n = 'Company'; e = { $_.VersionInfo.CompanyName }} |
        Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
    Write-Log "可执行文件清单：$csvPath"

    $index = 0
    foreach ($exe in $executables) {
        $index++
        $path = $exe.FullName
        $hash = Get-ShortHash -Text $path
        $ruleName = "$RulePrefix$hash"
        $description = "由 windows-maintenance-kit 建立：阻断 $AppName 的全部网络访问。"

        New-NetFirewallRule -Name "$ruleName-OUT" -DisplayName "$AppName 阻断联网 - $($exe.Name) [出站]" `
            -Group $RuleGroup -Direction Outbound -Action Block -Profile Any -Program $path `
            -Enabled True -Description $description | Out-Null

        New-NetFirewallRule -Name "$ruleName-IN" -DisplayName "$AppName 阻断联网 - $($exe.Name) [入站]" `
            -Group $RuleGroup -Direction Inbound -Action Block -Profile Any -Program $path `
            -Enabled True -Description $description | Out-Null

        if ($index % 10 -eq 0 -or $index -eq $executables.Count) {
            Write-Log "已建立 $index/$($executables.Count) 个程序的规则。"
        }
    }

    Write-Log "阻断完成：$($executables.Count * 2) 条规则，覆盖 $($executables.Count) 个可执行文件。"
}

function Invoke-Restore {
    Write-Log "开始恢复 $AppName 的联网权限。"

    $rules = @(Get-NetFirewallRule -Name "$RulePrefix*" -ErrorAction SilentlyContinue)
    if ($DryRun) {
        Write-Log "[DryRun] 将删除 $($rules.Count) 条阻断规则。"
    } elseif ($rules.Count -gt 0) {
        $rules | Remove-NetFirewallRule -ErrorAction SilentlyContinue
        Write-Log "已删除 $($rules.Count) 条阻断规则。"
    }

    $disabled = @(Get-RecordedDisabledRules)
    foreach ($item in $disabled) {
        if (-not $item.Name) { continue }
        if ($DryRun) {
            Write-Log "[DryRun] 将恢复入站放行规则：$($item.DisplayName) [$($item.Name)]"
        } else {
            Enable-NetFirewallRule -Name $item.Name -ErrorAction SilentlyContinue
            Write-Log "已恢复入站放行规则：$($item.DisplayName) [$($item.Name)]"
        }
    }

    $tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue |
        Where-Object { $_.TaskName -like "$TaskNamePrefix - $AppName*" })
    foreach ($task in $tasks) {
        if ($DryRun) {
            Write-Log "[DryRun] 将删除计划任务：$($task.TaskName)"
        } else {
            Unregister-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
            Write-Log "已删除计划任务：$($task.TaskName)"
        }
    }

    Write-Log '恢复完成。建议重启一次，让已缓存连接立即失效。'
}

# 补规则模式从保存的目录读取
$EffectivePaths = $AppPath
if ($Reapply -and -not $AppPath) {
    if (-not (Test-Path -LiteralPath $PathsPath)) { throw "找不到上次的目录记录：$PathsPath" }
    $EffectivePaths = @(Get-Content -LiteralPath $PathsPath -Raw -Encoding UTF8 | ConvertFrom-Json)
}

if ($Restore) {
    Invoke-Restore
} else {
    Invoke-Apply
    if (-not $Reapply -and -not $NoTask -and -not $DryRun) { Register-ReapplyTask }
}
