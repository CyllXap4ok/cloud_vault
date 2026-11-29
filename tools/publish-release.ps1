#Requires -Version 5.1
<#
.SYNOPSIS
    Публикует GitHub Release с артефактами из dist\release\<версия>.

.DESCRIPTION
    Создаёт релиз (или обновляет уже существующий с тем же тегом) и загружает
    файлы как assets. Токен берётся из переменной окружения GITHUB_TOKEN, а если
    её нет — из хранилища учётных данных git (обычная авторизация GitHub в
    Visual Studio / Git Credential Manager).

.PARAMETER Version
    Версия без префикса, например 0.0.1 (тег будет v0.0.1).

.PARAMETER Repo
    Репозиторий в виде owner/name.

.PARAMETER NotesFile
    Файл с текстом релиза (Markdown).

.PARAMETER AssetsDir
    Папка с файлами для загрузки. По умолчанию dist\release\<версия>.

.PARAMETER Draft
    Создать черновик вместо публикации.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$Repo = 'CyllXap4ok/cloud_vault',
    [string]$NotesFile,
    [string]$AssetsDir,
    [switch]$Draft
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $AssetsDir) { $AssetsDir = Join-Path $repoRoot "dist\release\$Version" }
if (-not $NotesFile) { $NotesFile = Join-Path $repoRoot "docs\RELEASE-$Version.md" }

if (-not (Test-Path -LiteralPath $AssetsDir)) {
    throw "Нет папки с артефактами: $AssetsDir (сначала tools\make-release.ps1)"
}
$assets = Get-ChildItem -LiteralPath $AssetsDir -File | Sort-Object Name
if ($assets.Count -eq 0) { throw "В папке нет файлов: $AssetsDir" }

# ReadAllText, а не Get-Content -Raw: последний в PS 5.1 отдаёт объект,
# и ConvertTo-Json раздувает заметки в сотни килобайт.
$body = if (Test-Path -LiteralPath $NotesFile) {
    [string][IO.File]::ReadAllText($NotesFile, [Text.Encoding]::UTF8)
} else {
    "Сейф Облако $Version"
}

# --- Токен --------------------------------------------------------------
$token = $env:GITHUB_TOKEN
if (-not $token) {
    $ask = "protocol=https`nhost=github.com`npath=$Repo.git`n`n" | git credential fill 2>$null
    $token = ((($ask | Select-String '^password=').Line) -replace '^password=', '').Trim()
}
if (-not $token) {
    throw 'Нет токена GitHub. Задайте GITHUB_TOKEN или один раз войдите через git.'
}

$headers = @{
    Authorization          = "token $token"
    'User-Agent'           = 'pvault-release'
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
}
$tag = "v$Version"
$api = "https://api.github.com/repos/$Repo"

# --- Релиз --------------------------------------------------------------
$release = $null
try {
    $release = Invoke-RestMethod -Uri "$api/releases/tags/$tag" -Headers $headers
    Write-Host "Релиз $tag уже существует — обновляем."
    $payload = @{ name = "Сейф Облако $Version"; body = $body; draft = [bool]$Draft } |
        ConvertTo-Json -Depth 4
    $release = Invoke-RestMethod -Uri "$api/releases/$($release.id)" -Method Patch `
        -Headers $headers -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($payload))
} catch {
    if ($_.Exception.Response.StatusCode.value__ -ne 404) { throw }
    Write-Host "Создаём релиз $tag…"
    $payload = @{
        tag_name         = $tag
        name             = "Сейф Облако $Version"
        body             = $body
        draft            = [bool]$Draft
        prerelease       = $false
    } | ConvertTo-Json -Depth 4
    $release = Invoke-RestMethod -Uri "$api/releases" -Method Post -Headers $headers `
        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($payload))
}

# --- Файлы --------------------------------------------------------------
$uploadBase = ($release.upload_url -split '\{')[0]
$existing = @{}
foreach ($item in $release.assets) { $existing[$item.name] = $item.id }

foreach ($file in $assets) {
    if ($existing.ContainsKey($file.Name)) {
        Write-Host "  заменяем $($file.Name)"
        Invoke-RestMethod -Uri "$api/releases/assets/$($existing[$file.Name])" -Method Delete -Headers $headers | Out-Null
    } else {
        Write-Host "  загружаем $($file.Name) ($([math]::Round($file.Length / 1MB, 1)) МБ)"
    }
    $url = '{0}?name={1}' -f $uploadBase, [uri]::EscapeDataString($file.Name)
    Invoke-RestMethod -Uri $url -Method Post -Headers $headers `
        -ContentType 'application/octet-stream' -InFile $file.FullName -TimeoutSec 1800 | Out-Null
}

Write-Host ''
Write-Host "Готово: $($release.html_url)"
