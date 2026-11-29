#Requires -Version 5.1
<#
.SYNOPSIS
    Собирает артефакты для GitHub Release.

.DESCRIPTION
    Пересобирает клиент (Windows и Android) и переносимый серверный набор,
    затем складывает готовые файлы в dist\release\<версия>:
      PVault-<версия>-Windows-x64.zip
      PVault-<версия>-android.apk
      PVault-<версия>-Server.zip
      SHA256SUMS.txt
    Дальше эти файлы прикрепляются к релизу (см. docs/RELEASING.md).

.PARAMETER Version
    Версия без префикса, например 0.0.1 (тег будет v0.0.1).

.PARAMETER Server
    Адрес сервера, вшиваемый в клиенты по умолчанию. По умолчанию не
    вшивается: Windows-клиент берёт http://127.0.0.1:8080, а на телефоне
    адрес вводится в приложении («Адрес сервера»).

.PARAMETER SkipBuild
    Не пересобирать клиент — взять уже собранные файлы из build\.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$Server = '',
    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$client = Join-Path $repo 'vault-cloud\vault_client'
$out = Join-Path $repo "dist\release\$Version"
$serverBundle = Join-Path $repo 'dist\PVault Server'

if (Test-Path -LiteralPath $out) {
    Remove-Item -LiteralPath $out -Recurse -Force
}
New-Item -ItemType Directory -Path $out -Force | Out-Null

if (-not $SkipBuild) {
    Write-Host 'Собираем Windows-клиент…'
    Push-Location $client
    try {
        & flutter build windows --release "--dart-define=VAULT_SERVER=$Server"
        if ($LASTEXITCODE -ne 0) { throw "flutter build windows: код $LASTEXITCODE" }

        Write-Host 'Собираем Android-клиент…'
        # libsodium на Android собирается через make: нужны MSYS2/Git Bash в PATH.
        $env:PATH = "C:\Program Files\Git\usr\bin;C:\msys64\usr\bin;$env:PATH"
        & flutter build apk --release "--dart-define=VAULT_SERVER=$Server"
        if ($LASTEXITCODE -ne 0) { throw "flutter build apk: код $LASTEXITCODE" }
    } finally {
        Pop-Location
    }
}

Write-Host 'Собираем переносимый серверный набор…'
& (Join-Path $repo 'vault-cloud\scripts\export-bundle.ps1') -OutputDirectory $serverBundle
if ($LASTEXITCODE -ne 0) { throw "export-bundle.ps1: код $LASTEXITCODE" }

# Сервер: логи запусков в релиз не нужны.
$logs = Join-Path $serverBundle 'logs'
if (Test-Path -LiteralPath $logs) { Remove-Item -LiteralPath $logs -Recurse -Force }

# .env для публичного релиза: свой пароль у каждой установки, сервер закрыт
# снаружи (наружу — только Tailscale).
$bytes = New-Object byte[] 24
[System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$dbPassword = [Convert]::ToBase64String($bytes).Replace('+', 'A').Replace('/', 'b').TrimEnd('=')
$releaseEnv = @"
# Пароль базы этой установки. Смените ДО первого запуска, если хотите свой.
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
[System.IO.File]::WriteAllText(
    (Join-Path $serverBundle '.env'),
    $releaseEnv.Replace("`r`n", "`n"),
    (New-Object System.Text.UTF8Encoding($false))
)

Write-Host 'Упаковываем архивы…'

# Папки внутри архивов называются так же, как в инструкции.
$stageWin = Join-Path $repo 'dist\PVault Windows Client'
if (Test-Path -LiteralPath $stageWin) { Remove-Item -LiteralPath $stageWin -Recurse -Force }
Copy-Item -LiteralPath (Join-Path $client 'build\windows\x64\runner\Release') `
    -Destination $stageWin -Recurse
$builtExe = Join-Path $stageWin 'vault_client.exe'
if (Test-Path -LiteralPath $builtExe) { Rename-Item -LiteralPath $builtExe -NewName 'PVault.exe' }

$windowsZip = Join-Path $out "PVault-$Version-Windows-x64.zip"
Compress-Archive -LiteralPath $stageWin -DestinationPath $windowsZip -CompressionLevel Optimal

$serverZip = Join-Path $out "PVault-$Version-Server.zip"
Compress-Archive -LiteralPath $serverBundle -DestinationPath $serverZip -CompressionLevel Fastest

Copy-Item -LiteralPath (Join-Path $client 'build\app\outputs\flutter-apk\app-release.apk') `
    -Destination (Join-Path $out "PVault-$Version-android.apk")

# Контрольные суммы
$lines = Get-ChildItem -LiteralPath $out -File |
    Where-Object { $_.Name -ne 'SHA256SUMS.txt' } |
    Sort-Object Name |
    ForEach-Object { '{0}  {1}' -f (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower(), $_.Name }
[System.IO.File]::WriteAllLines(
    (Join-Path $out 'SHA256SUMS.txt'),
    $lines,
    (New-Object System.Text.UTF8Encoding($false))
)

Write-Host ''
Write-Host "Готово: $out"
Get-ChildItem -LiteralPath $out -File |
    Sort-Object Name |
    ForEach-Object { '  {0,-40} {1,7:N1} МБ' -f $_.Name, ($_.Length / 1MB) }

Write-Host ''
Write-Host 'Выгрузка (нужен GitHub CLI):'
Write-Host ("  gh release create v{0} `"{1}\PVault-{0}-Windows-x64.zip`" `"{1}\PVault-{0}-android.apk`" `"{1}\PVault-{0}-Server.zip`" `"{1}\SHA256SUMS.txt`" --title `"Сейф Облако {0}`" --notes-file CHANGELOG.md" -f $Version, $out)
