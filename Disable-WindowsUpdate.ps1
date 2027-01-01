#Requires -Version 5.1
<#
.SYNOPSIS
    彻底停用 Windows 自动更新（策略 + 服务 + 计划任务三层），并支持完整恢复。

.DESCRIPTION
    单改组策略往往拦不住 Windows：Update Orchestrator 与 WaaS 修复服务会把 wuauserv 重新拉起来。
    本脚本按依赖顺序处理：
      1. 写 NoAutoUpdate / AUOptions 策略；
      2. 先停 WaaSMedicSvc（它负责把被禁用的更新服务修回去）；
      3. 停 wuauserv、UsoSvc，并把注册表 Start 值落成 4，避免“禁用后又被改回手动”；
      4. 禁用 WindowsUpdate / UpdateOrchestrator / WaaSMedic 下的计划任务（受 TrustedInstaller 保护的会报拒绝访问，属正常）。

    全程写日志，恢复时按微软默认值还原：wuauserv=手动、UsoSvc=自动（延迟）、WaaSMedicSvc=手动。

.PARAMETER Restore
    恢复 Windows 更新到默认状态。

.PARAMETER DataDir
    日志目录，默认 %ProgramData%\WindowsUpdateControl。

.PARAMETER DryRun
    只打印将要改动的项目，不写注册表、不动服务。

.EXAMPLE
    .\Disable-WindowsUpdate.ps1

.EXAMPLE
    .\Disable-WindowsUpdate.ps1 -Restore

.NOTES
    需要管理员权限。停用期间不会收到安全补丁，请自行评估风险；建议配合“定期手动检查更新”使用。
#>
[CmdletBinding()]
param(
    [switch]$Restore,
    [string]$DataDir,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'

if (-not $DataDir) { $DataDir = Join-Path $env:ProgramData 'WindowsUpdateControl' }

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -and -not $DryRun) {
    $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-DataDir', "`"$DataDir`"")
    if ($Restore) { $argv += '-Restore' }
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argv -Verb RunAs
    exit
}

if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
$mode = if ($Restore) { 'restore' } else { 'disable' }
$LogPath = Join-Path $DataDir ("$mode-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))

function Write-Log {
    param([string]$Message)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    if (-not $DryRun) { Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8 }
    Write-Host $line
}

function Set-ServiceStartValue {
    param([string]$ServiceName, [int]$StartValue)
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    try {
        if ($DryRun) {
            Write-Log "[DryRun] 将把 $ServiceName 的 Start 设为 $StartValue"
            return $true
        }
        Set-ItemProperty -Path $key -Name Start -Value $StartValue -Type DWord -ErrorAction Stop
        Write-Log "$ServiceName 注册表 Start=$StartValue"
        return $true
    } catch {
        Write-Log "WARN 无法写入 $ServiceName 的 Start 值：$($_.Exception.Message)"
        return $false
    }
}

function Disable-ServicePersistent {
    param([string]$ServiceName)

    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        if ($DryRun) {
            Write-Log "[DryRun] 将停止并禁用服务 $ServiceName"
            return
        }

        Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        & sc.exe stop $ServiceName | Out-Null
        & sc.exe config $ServiceName start= disabled | Out-Null
        Set-ItemProperty -Path $key -Name Start -Value 4 -Type DWord -ErrorAction SilentlyContinue

        Start-Sleep -Seconds 2
        $service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        $startValue = if (Test-Path $key) { (Get-ItemProperty -Path $key -Name Start -ErrorAction SilentlyContinue).Start } else { $null }

        if ($service -and $service.Status -eq 'Stopped' -and $service.StartType -eq 'Disabled' -and $startValue -eq 4) {
            Write-Log "服务 $ServiceName 已停止并持久禁用（第 $attempt 次尝试）"
            return
        }
        Write-Log "第 $attempt 次重试 $ServiceName：Status=$($service.Status)，StartType=$($service.StartType)，RegistryStart=$startValue"
    }
    Write-Log "WARN 服务 $ServiceName 未达到预期禁用状态"
}

$taskPaths = @(
    '\Microsoft\Windows\WindowsUpdate\',
    '\Microsoft\Windows\UpdateOrchestrator\',
    '\Microsoft\Windows\WaaSMedic\'
)

try {
    if (-not $Restore) {
        Write-Log '=== 开始停用 Windows 更新 ==='

        $auKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
        if ($DryRun) {
            Write-Log "[DryRun] 将写入策略 $auKey ：NoAutoUpdate=1、AUOptions=1"
        } else {
            New-Item -Path $auKey -Force | Out-Null
            New-ItemProperty -Path $auKey -Name NoAutoUpdate -Value 1 -PropertyType DWord -Force | Out-Null
            New-ItemProperty -Path $auKey -Name AUOptions -Value 1 -PropertyType DWord -Force | Out-Null
            Write-Log '策略已写入：NoAutoUpdate=1；AUOptions=1'
        }

        # 先停修复服务，否则它会把 wuauserv 拉回来
        Write-Log '--- 先处理 WaaS 修复服务 ---'
        Stop-Service -Name WaaSMedicSvc -Force -ErrorAction SilentlyContinue
        if (-not $DryRun) { & sc.exe config WaaSMedicSvc start= disabled | Out-Null }
        Set-ServiceStartValue -ServiceName 'WaaSMedicSvc' -StartValue 4 | Out-Null

        Write-Log '--- 停用更新服务 ---'
        Disable-ServicePersistent -ServiceName 'wuauserv'
        Disable-ServicePersistent -ServiceName 'UsoSvc'

        Write-Log '--- 禁用更新相关计划任务 ---'
        foreach ($taskPath in $taskPaths) {
            $tasks = Get-ScheduledTask -TaskPath $taskPath -ErrorAction SilentlyContinue
            foreach ($task in $tasks) {
                if ($DryRun) {
                    Write-Log "[DryRun] 将禁用计划任务 $($task.TaskPath)$($task.TaskName)"
                    continue
                }
                try {
                    Disable-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction Stop | Out-Null
                    Write-Log "已禁用计划任务 $($task.TaskPath)$($task.TaskName)"
                } catch {
                    Write-Log "WARN 无法禁用计划任务 $($task.TaskPath)$($task.TaskName)：$($_.Exception.Message)"
                }
            }
        }
    } else {
        Write-Log '=== 开始恢复 Windows 更新 ==='

        $auKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
        if ($DryRun) {
            Write-Log '[DryRun] 将删除 NoAutoUpdate / AUOptions 策略值'
        } elseif (Test-Path $auKey) {
            Remove-ItemProperty -Path $auKey -Name NoAutoUpdate -ErrorAction SilentlyContinue
            Remove-ItemProperty -Path $auKey -Name AUOptions -ErrorAction SilentlyContinue
            Write-Log '已删除 NoAutoUpdate / AUOptions 策略值'
        }

        # 微软默认值：wuauserv=手动(3)、UsoSvc=自动延迟(2)、WaaSMedicSvc=手动(3)
        $defaults = @{ 'wuauserv' = 3; 'UsoSvc' = 2; 'WaaSMedicSvc' = 3 }
        foreach ($name in $defaults.Keys) {
            Set-ServiceStartValue -ServiceName $name -StartValue $defaults[$name] | Out-Null
            if (-not $DryRun -and $name -eq 'UsoSvc') {
                Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\UsoSvc" -Name DelayedAutostart -Value 1 -Type DWord -ErrorAction SilentlyContinue
            }
        }

        foreach ($name in $defaults.Keys) {
            if ($DryRun) { Write-Log "[DryRun] 将恢复服务启动类型 $name"; continue }
            $startup = switch ($name) {
                'wuauserv' { 'Manual' }
                'UsoSvc' { 'Automatic' }
                default { 'Manual' }
            }
            try {
                Set-Service -Name $name -StartupType $startup -ErrorAction Stop
                if ($name -ne 'WaaSMedicSvc') { Start-Service -Name $name -ErrorAction SilentlyContinue }
                Write-Log "服务 $name 启动类型恢复为 $startup"
            } catch {
                Write-Log "WARN 恢复服务 $name 失败：$($_.Exception.Message)"
            }
        }

        foreach ($taskPath in $taskPaths) {
            $tasks = Get-ScheduledTask -TaskPath $taskPath -ErrorAction SilentlyContinue
            foreach ($task in $tasks) {
                if ($DryRun) {
                    Write-Log "[DryRun] 将启用计划任务 $($task.TaskPath)$($task.TaskName)"
                    continue
                }
                try {
                    Enable-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction Stop | Out-Null
                    Write-Log "已启用计划任务 $($task.TaskPath)$($task.TaskName)"
                } catch {
                    Write-Log "WARN 无法启用计划任务 $($task.TaskPath)$($task.TaskName)：$($_.Exception.Message)"
                }
            }
        }
    }

    Write-Log '--- 当前服务状态 ---'
    foreach ($name in @('wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'BITS')) {
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($service) { Write-Log ("{0}：Status={1}，StartType={2}" -f $service.Name, $service.Status, $service.StartType) }
    }

    $policy = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -ErrorAction SilentlyContinue
    if ($policy) { Write-Log ("策略：NoAutoUpdate={0}，AUOptions={1}" -f $policy.NoAutoUpdate, $policy.AUOptions) }

    Write-Log $(if ($Restore) { '=== 恢复完成，重启后完全生效 ===' } else { '=== 停用完成，重启后完全生效 ===' })
} catch {
    Write-Log "FATAL：$($_.Exception.Message)"
    throw
}
