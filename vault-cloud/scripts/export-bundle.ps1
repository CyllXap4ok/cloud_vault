#Requires -Version 5.1
<#
.SYNOPSIS
    Собирает переносимый набор сервера «Сейф Облако» для другого компьютера.

.DESCRIPTION
    Собирает образ API и выгружает все три образа (api, postgres, caddy) в один
    файл images.tar через docker save. Рядом кладутся compose.yaml, Caddyfile,
    папка server (схема БД), скрипты запуска и готовый .env с новым паролем БД.

    На другом компьютере нужно только установить Docker Desktop, скопировать
    папку и запустить start-server.cmd — скрипт сам загрузит образы при первом
    старте.

.PARAMETER OutputDirectory
    Куда сложить набор (по умолчанию vault-cloud/dist/vault-server).
#>
[CmdletBinding()]
param(
    [string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
if (-not $OutputDirectory) {
    $OutputDirectory = Join-Path $root 'dist\vault-server'
}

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

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    throw 'Docker не найден в PATH. Установи Docker Desktop.'
}

# 1. Собираем образ API под фиксированным именем из compose.yaml.
Write-Host 'Собираем образ API…'
Push-Location -LiteralPath $root
try {
    $build = Invoke-Docker -Arguments @('compose', 'build', 'api')
} finally {
    Pop-Location
}
$build.Output | ForEach-Object { Write-Host $_ }
if ($build.Code -ne 0) {
    throw "docker compose build завершился с кодом $($build.Code)."
}

# 2. Готовим папку набора.
if (Test-Path -LiteralPath $OutputDirectory) {
    Remove-Item -LiteralPath $OutputDirectory -Recurse -Force
}
New-Item -ItemType Directory -Path $OutputDirectory | Out-Null

Write-Host "Выгружаем образы в $OutputDirectory\images.tar (это займёт несколько минут)…"
$tarPath = Join-Path $OutputDirectory 'images.tar'
$save = Invoke-Docker -Arguments @(
    'save', '-o', $tarPath, 'vault-api:local', 'postgres:16', 'caddy:2.10'
)
if ($save.Code -ne 0) {
    $save.Output | ForEach-Object { Write-Host $_ }
    throw "docker save завершился с кодом $($save.Code)."
}

# 3. Файлы, нужные для запуска: без них compose не поднимется.
Copy-Item -LiteralPath (Join-Path $root 'compose.yaml') -Destination $OutputDirectory
Copy-Item -LiteralPath (Join-Path $root 'Caddyfile') -Destination $OutputDirectory
Copy-Item -LiteralPath (Join-Path $root 'server') -Destination $OutputDirectory -Recurse

# Пошаговая инструкция для тех, кому передают набор.
$guide = Join-Path (Split-Path -Parent $root) 'ИНСТРУКЦИЯ ПО УСТАНОВКЕ.md'
if (Test-Path -LiteralPath $guide) {
    Copy-Item -LiteralPath $guide -Destination $OutputDirectory
}

Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' |
    Where-Object { $_.Name -ne 'export-bundle.ps1' } |
    Copy-Item -Destination $OutputDirectory
Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.cmd' |
    Copy-Item -Destination $OutputDirectory

# 4. .env переносим как есть: пароль базы должен совпадать с тем,
#    с каким создан том vault-cloud_pgdata (иначе API не войдёт в базу).
$sourceEnv = Join-Path $root '.env'
if (Test-Path -LiteralPath $sourceEnv) {
    Copy-Item -LiteralPath $sourceEnv -Destination (Join-Path $OutputDirectory '.env')
} else {
    $bytes = New-Object byte[] 24
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $dbPassword = [Convert]::ToBase64String($bytes).Replace('+', 'A').Replace('/', 'b').TrimEnd('=')

    $envText = @"
# Создано scripts/export-bundle.ps1 — пароль базы уникален для этой установки.
POSTGRES_PASSWORD=$dbPassword
ALLOW_SIGNUP=1
SITE_ADDRESS=:80
BIND_IP=127.0.0.1
HTTP_PORT=8080
HTTPS_PORT=8443

# Адрес сервера для OAuth и ссылок в письмах (для локальной работы не нужен).
PUBLIC_URL=http://localhost:8080

# Код подтверждения возвращается в ответе API — почта не нужна.
AUTH_ECHO_CODES=1

SMTP_HOST=
SMTP_PORT=587
SMTP_USER=
SMTP_PASSWORD=
SMTP_FROM=
SMTP_TLS=1

GOOGLE_CLIENT_ID=
GOOGLE_CLIENT_SECRET=
YANDEX_CLIENT_ID=
YANDEX_CLIENT_SECRET=
"@
    # .env без BOM: его читает docker compose.
    [System.IO.File]::WriteAllText(
        (Join-Path $OutputDirectory '.env'),
        $envText.Replace("`r`n", "`n"),
        (New-Object System.Text.UTF8Encoding($false))
    )
}

# 5. Короткая инструкция для другого компьютера.
$readme = @'
Сейф Облако — переносимый сервер
===============================

Подробная пошаговая инструкция — в файле ИНСТРУКЦИЯ ПО УСТАНОВКЕ.md рядом.

Доступ из любой сети — Tailscale (бесплатно):
  скачать:      https://tailscale.com/download
  аккаунт:      https://login.tailscale.com
  включить HTTPS: https://login.tailscale.com/admin/dns
  команда:      tailscale serve --bg 8080
  документация: https://tailscale.com/docs/features/tailscale-serve

Что нужно на новом компьютере:
  1. Docker Desktop для Windows (бесплатный): https://www.docker.com/products/docker-desktop/
     При установке оставь галочку WSL 2. После установки запусти Docker Desktop
     и дождись, пока он напишет "Engine running".

Запуск:
  2. Скопируй эту папку целиком на новый компьютер (можно с флешки).
  3. Двойной щелчок по start-server.cmd.
     Первый запуск идёт дольше: скрипт загружает образы из images.tar.
  4. Проверка: http://127.0.0.1:8080/health в браузере.

Автозапуск при входе в Windows:
  .\install-autostart.ps1        (выключить: .\uninstall-autostart.ps1)

Адрес сервера и доступ с телефона:
  * по умолчанию сервер слушает только этот компьютер (BIND_IP=127.0.0.1);
  * чтобы открыть доступ по локальной сети, поставь BIND_IP=0.0.0.0 в .env
    и перезапусти: docker compose up -d;
  * приложение на телефоне должно быть собрано с адресом этого компьютера:
    flutter build apk --release --dart-define=VAULT_SERVER=http://<IP>:8080
    (и этот IP должен быть в network_security_config.xml проекта).

Данные:
  * всё лежит в томе Docker vault-cloud_pgdata (имя проекта закреплено
    в compose.yaml, поэтому папку можно переименовать и перенести — база та же);
  * .env обязательно переносить вместе с папкой: пароль базы должен совпадать
    с тем, с каким создан том, иначе API не войдёт в базу;
  * резервная копия: docker compose exec db pg_dump -U vault vault > db-backup.sql
  * полная очистка: docker compose down -v  (удалит аккаунты и файлы).

Пароль базы — в .env (POSTGRES_PASSWORD). Файлы зашифрованы на клиенте:
без пароля хранилища и ключа восстановления их не прочитает никто.
'@

[System.IO.File]::WriteAllText(
    (Join-Path $OutputDirectory 'ПРОЧТИ-МЕНЯ.txt'),
    $readme.Replace("`r`n", "`n"),
    (New-Object System.Text.UTF8Encoding($true))
)

$size = [math]::Round((Get-Item -LiteralPath $tarPath).Length / 1GB, 2)
Write-Host ''
Write-Host "Готово: $OutputDirectory"
Write-Host "Размер images.tar: $size ГБ"
Write-Host 'Скопируй папку на другой компьютер и запусти start-server.cmd.'
