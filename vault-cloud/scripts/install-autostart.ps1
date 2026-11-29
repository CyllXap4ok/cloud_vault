#Requires -Version 5.1
<#
.SYNOPSIS
    Включает автозапуск локального сервера при входе в Windows.

.DESCRIPTION
    Создаёт задачу планировщика, которая через несколько секунд после входа
    в Windows запускает scripts/start-server.ps1 скрыто (без окна).
    Задача работает от текущего пользователя и не требует прав администратора.
    Сервер поднимает Docker, поэтому задача стартует после входа в систему,
    а не при включении компьютера.

.PARAMETER TaskName
    Имя задачи в планировщике.

.PARAMETER DelaySeconds
    Задержка после входа, чтобы сеть и профиль успели подняться.
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'Сейф Облако — сервер',
    [int]$DelaySeconds = 30
)

$ErrorActionPreference = 'Stop'

$startScript = Join-Path $PSScriptRoot 'start-server.ps1'
if (-not (Test-Path -LiteralPath $startScript)) {
    throw "Не найден $startScript"
}

$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $startScript)

$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
# MSFT_TaskLogonTrigger.Delay — пауза в формате ISO 8601.
$trigger.Delay = ('PT{0}S' -f $DelaySeconds)

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 0) `
    -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Settings $settings -Description 'Локальный сервер «Сейф Облако» (Docker Compose)' `
    -Force | Out-Null

Write-Host "Автозапуск включён: задача «$TaskName»."
Write-Host "Старт — через $DelaySeconds с после входа в Windows, окно не открывается."
Write-Host ''
Write-Host 'Запустить прямо сейчас:  Start-ScheduledTask -TaskName ' -NoNewline
Write-Host ("'{0}'" -f $TaskName)
Write-Host 'Выключить автозапуск:   .\uninstall-autostart.ps1'
Write-Host "Журнал: $((Join-Path (Split-Path -Parent $PSScriptRoot) 'logs'))"
