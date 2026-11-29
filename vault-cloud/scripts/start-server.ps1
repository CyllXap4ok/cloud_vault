#Requires -Version 5.1
<#
.SYNOPSIS
    Поднимает локальный сервер «Сейф Облако» и ждёт его готовности.

.DESCRIPTION
    Запускает контейнеры из vault-cloud/compose.yaml. Если Docker Desktop ещё
    не работает, скрипт сам его открывает и ждёт движок, а затем ждёт, пока API
    ответит на /health. Подходит и для ручного запуска, и для автозапуска
    (см. install-autostart.ps1). Всё, что происходит, пишется в vault-cloud/logs.

.PARAMETER WaitSeconds
    Сколько секунд ждать Docker и API (по умолчанию 240).
#>
[CmdletBinding()]
param(
    [int]$WaitSeconds = 240
)

$ErrorActionPreference = 'Stop'

# Скрипт лежит либо в vault-cloud\scripts (рядом с папкой сервера),
# либо в корне переносимого набора — ищем ту папку, где есть compose.yaml.
$root = @($PSScriptRoot, (Split-Path -Parent $PSScriptRoot)) |
    Where-Object { $_ -and (Test-Path -LiteralPath (Join-Path $_ 'compose.yaml')) } |
    Select-Object -First 1
if (-not $root) {
    $root = Split-Path -Parent $PSScriptRoot
    Write-Host "Не найден compose.yaml рядом со скриптом ($PSScriptRoot)."
    Write-Host 'Скопируй папку сервера целиком: compose.yaml, Caddyfile, .env, server\, images.tar и скрипты.'
    exit 1
}

$logDir = Join-Path $root 'logs'
if (-not (Test-Path -LiteralPath $logDir)) {
    New-Item -ItemType Directory -Path $logDir | Out-Null
}
$logFile = Join-Path $logDir ('server-{0}.log' -f (Get-Date -Format 'yyyy-MM-dd'))

function Write-Log {
    param([string]$Message)
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    Write-Host $line
}

<#
    Docker пишет часть вывода в stderr, а при $ErrorActionPreference = 'Stop'
    такие строки PowerShell считает ошибкой и обрывает скрипт. Поэтому вызов
    идёт с 'Continue', а результат и код возврата возвращаются наверх.
#>
function Invoke-Docker {
    param([string[]]$Arguments)

    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& docker @Arguments 2>&1)
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }

    [pscustomobject]@{ Output = $output; Code = $code }
}

function Test-DockerEngine {
    $result = Invoke-Docker -Arguments @('info', '--format', '{{.ServerVersion}}')
    return ($result.Code -eq 0)
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Log 'Docker не найден в PATH. Установи Docker Desktop и запусти скрипт снова.'
    exit 1
}

# 1. Движок Docker: при необходимости запускаем Docker Desktop и ждём.
Write-Log 'Проверяем Docker…'
if (-not (Test-DockerEngine)) {
    $desktop = 'C:\Program Files\Docker\Docker\Docker Desktop.exe'
    if (Test-Path -LiteralPath $desktop) {
        Write-Log 'Docker не отвечает — запускаем Docker Desktop.'
        Start-Process -FilePath $desktop | Out-Null
    } else {
        Write-Log 'Docker Desktop не найден в стандартном месте, ждём движок как есть.'
    }
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        if (Test-DockerEngine) { break }
    }
    if (-not (Test-DockerEngine)) {
        Write-Log 'Docker не запустился за отведённое время. Сервер не поднят.'
        exit 1
    }
}
Write-Log 'Docker готов.'

# 2. Перенос с другого компьютера: если рядом лежит images.tar, а образа ещё
#    нет — загружаем его один раз (потом образ остаётся в Docker).
$bundleTar = Join-Path $root 'images.tar'
if (Test-Path -LiteralPath $bundleTar) {
    $images = Invoke-Docker -Arguments @('images', '-q', 'vault-api:local')
    if (($images.Output -join '').Trim().Length -eq 0) {
        Write-Log 'Первый запуск: загружаем образы из images.tar (это займёт несколько минут)…'
        $load = Invoke-Docker -Arguments @('load', '-i', $bundleTar)
        foreach ($line in $load.Output) { Write-Log "$line" }
        if ($load.Code -ne 0) {
            Write-Log "Не удалось загрузить образы (код $($load.Code))."
            exit 1
        }
    }
}

# 3. Контейнеры базы, API и Caddy.
Write-Log "Поднимаем контейнеры в $root"
Push-Location -LiteralPath $root
try {
    $up = Invoke-Docker -Arguments @('compose', 'up', '-d')
} finally {
    Pop-Location
}
foreach ($line in $up.Output) { Write-Log "$line" }
if ($up.Code -ne 0) {
    Write-Log "docker compose up завершился с кодом $($up.Code)."
    exit 1
}

# 4. Ждём ответа API на /health (порт берём из .env).
$port = 8080
$envFile = Join-Path $root '.env'
if (Test-Path -LiteralPath $envFile) {
    $match = Select-String -LiteralPath $envFile -Pattern '^\s*HTTP_PORT\s*=\s*(\d+)' |
        Select-Object -First 1
    if ($match) { $port = [int]$match.Matches[0].Groups[1].Value }
}
$url = "http://127.0.0.1:$port/health"

$deadline = (Get-Date).AddSeconds($WaitSeconds)
while ((Get-Date) -lt $deadline) {
    try {
        $response = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 3
        if ($response.StatusCode -eq 200) {
            Write-Log "Сервер отвечает: $url"
            exit 0
        }
    } catch {
        Start-Sleep -Seconds 2
    }
}

Write-Log "Сервер не ответил на $url. Логи: docker compose logs api"
exit 1
