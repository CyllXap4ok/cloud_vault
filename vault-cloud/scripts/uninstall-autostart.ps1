#Requires -Version 5.1
<#
.SYNOPSIS
    Выключает автозапуск локального сервера.

.DESCRIPTION
    Удаляет задачу планировщика, созданную install-autostart.ps1.
    Сами контейнеры продолжают работать, пока их не остановят
    (docker compose stop).
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'Сейф Облако — сервер'
)

$ErrorActionPreference = 'Stop'

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if (-not $task) {
    Write-Host "Задача «$TaskName» не найдена — автозапуск и так выключен."
    exit 0
}

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
Write-Host "Автозапуск выключен: задача «$TaskName» удалена."
