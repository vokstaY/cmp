<#
.SYNOPSIS
  Собирает MSIX-пакет CMP для Microsoft Store (и, по желанию, подписывает его для локальной проверки).

.EXAMPLE
  # Пакет для загрузки в Partner Center (подпись не нужна: Store подписывает сам):
  powershell -ExecutionPolicy Bypass -File packaging\msix\build-msix.ps1 -Build

.EXAMPLE
  # Пакет для проверки на своём ПК: самоподписанный сертификат + установка.
  powershell -ExecutionPolicy Bypass -File packaging\msix\build-msix.ps1 -Build -Sign -Install

.NOTES
  Нужен Windows SDK (makeappx.exe, makepri.exe, signtool.exe) — ставится вместе с
  Visual Studio Build Tools (компонент «Windows 10/11 SDK») или отдельно:
  https://developer.microsoft.com/windows/downloads/windows-sdk/
  libmpv-2.dll положите в target\release\ (или укажите -LibmpvPath).
#>
param(
    [switch]$Build,                                  # сначала cargo build --release
    [string]$ExePath = "target\release\CMP.exe",
    [string]$LibmpvPath = "target\release\libmpv-2.dll",
    [string]$OutDir = "dist\msix",
    [string]$Version = "",                           # по умолчанию из Cargo.toml (X.Y.Z -> X.Y.Z.0)
    [switch]$Sign,                                   # самоподписанный сертификат, только для локальной проверки
    [switch]$Install                                 # установить подписанный пакет (просит права администратора один раз)
)

$ErrorActionPreference = "Stop"
$Root = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
Set-Location $Root
$Here = Join-Path $Root "packaging\msix"

function Step($text) { Write-Host "==> $text" -ForegroundColor Cyan }

function Find-SdkTool([string]$name) {
    $cmd = Get-Command $name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $kits = Join-Path ${env:ProgramFiles(x86)} "Windows Kits\10\bin"
    $hit = Get-ChildItem $kits -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^10\.\d+\.\d+\.\d+$' } |
        Sort-Object { [version]$_.Name } -Descending |
        ForEach-Object { Join-Path $_.FullName "x64\$name" } |
        Where-Object { Test-Path $_ } |
        Select-Object -First 1
    if (-not $hit) {
        throw "Не найден $name. Установите Windows SDK: https://developer.microsoft.com/windows/downloads/windows-sdk/"
    }
    return $hit
}

function Invoke-Tool([string]$exe, [string[]]$toolArgs) {
    & $exe @toolArgs
    if ($LASTEXITCODE -ne 0) { throw "$([IO.Path]::GetFileName($exe)) завершился с кодом $LASTEXITCODE" }
}

# --- 1. Сборка exe ----------------------------------------------------------------------
if ($Build) {
    Step "cargo build --release"
    & cargo build --release
    if ($LASTEXITCODE -ne 0) { throw "cargo build завершился с ошибкой" }
}
foreach ($f in @($ExePath, $LibmpvPath)) {
    if (-not (Test-Path $f)) { throw "Нет файла $f" }
}

# --- 2. Версия и идентичность ----------------------------------------------------------
if (-not $Version) {
    $m = Select-String -Path "Cargo.toml" -Pattern '^version\s*=\s*"(\d+)\.(\d+)\.(\d+)"' | Select-Object -First 1
    if (-not $m) { throw "Не удалось прочитать версию из Cargo.toml" }
    $g = $m.Matches[0].Groups
    $Version = "$($g[1].Value).$($g[2].Value).$($g[3].Value).0"
}
$parts = $Version.Split(".")
if ($parts.Count -ne 4 -or $parts[3] -ne "0") { throw "Версия пакета должна быть вида X.Y.Z.0 (четвёртую часть Store оставляет себе): $Version" }
if ($parts[0] -eq "0") {
    if (-not $Sign) {
        throw "Store не принимает версию пакета, начинающуюся с 0 ($Version). Перед публикацией поднимите версию в Cargo.toml до 1.0.0 (или передайте -Version 1.0.0.0)."
    }
    $Version = "1.$($parts[1]).$($parts[2]).0"
    Write-Warning "Версия 0.x недопустима для MSIX; для локальной проверки пакет получит версию $Version."
}

$id = Get-Content (Join-Path $Here "store-identity.json") -Raw -Encoding UTF8 | ConvertFrom-Json
$isPlaceholder = $id.IdentityName -eq "CMP.LocalTest"
if ($isPlaceholder -and -not $Sign) {
    Write-Warning "В store-identity.json заглушки. Такой пакет Partner Center не примет — заполните его из Product identity."
}

# --- 3. Сверка расширений с src/formats.rs ---------------------------------------------
Step "Проверка списка расширений"
$formats = Get-Content "src\formats.rs" -Raw -Encoding UTF8
$codeExts = New-Object System.Collections.Generic.List[string]
foreach ($name in @("VIDEO_EXTS", "AUDIO_EXTS")) {
    $block = [regex]::Match($formats, "$name\s*:\s*&\[&str\]\s*=\s*&\[(.*?)\];", "Singleline").Groups[1].Value
    [regex]::Matches($block, '"(\w+)"') | ForEach-Object { $codeExts.Add("." + $_.Groups[1].Value) }
}
$manifestTemplate = Get-Content (Join-Path $Here "AppxManifest.xml") -Raw -Encoding UTF8
$manifestExts = [regex]::Matches($manifestTemplate, '<uap:FileType>([^<]+)</uap:FileType>') | ForEach-Object { $_.Groups[1].Value }
$diff = Compare-Object ($codeExts | Sort-Object) ($manifestExts | Sort-Object)
if ($diff) {
    $diff | Format-Table | Out-String | Write-Host
    throw "Расширения в AppxManifest.xml не совпадают с src/formats.rs (<= только в коде, => только в манифесте)"
}

# --- 4. Раскладка пакета ---------------------------------------------------------------
Step "Раскладка пакета, версия $Version"
$layout = Join-Path $OutDir "layout"
if (Test-Path $layout) { Remove-Item $layout -Recurse -Force }
New-Item -ItemType Directory -Force -Path $layout | Out-Null
Copy-Item $ExePath (Join-Path $layout "CMP.exe")
Copy-Item $LibmpvPath (Join-Path $layout "libmpv-2.dll")
Copy-Item (Join-Path $Here "Assets") (Join-Path $layout "Assets") -Recurse
foreach ($doc in @("LICENSE", "THIRD-PARTY-NOTICES.md")) {
    if (Test-Path $doc) { Copy-Item $doc $layout }
}

$manifest = $manifestTemplate.
    Replace("{{IDENTITY_NAME}}", $id.IdentityName).
    Replace("{{PUBLISHER}}", [Security.SecurityElement]::Escape($id.Publisher)).
    Replace("{{PUBLISHER_DISPLAY_NAME}}", [Security.SecurityElement]::Escape($id.PublisherDisplayName)).
    Replace("{{DISPLAY_NAME}}", [Security.SecurityElement]::Escape($id.DisplayName)).
    Replace("{{VERSION}}", $Version)
$manifestPath = Join-Path (Resolve-Path $layout).Path "AppxManifest.xml"
[IO.File]::WriteAllText($manifestPath, $manifest, (New-Object Text.UTF8Encoding($false)))

# --- 5. resources.pri (иконки разных масштабов) ----------------------------------------
Step "makepri"
$makepri = Find-SdkTool "makepri.exe"
$priConfig = Join-Path $OutDir "priconfig.xml"
Invoke-Tool $makepri @("createconfig", "/cf", $priConfig, "/dq", "en-US_ru-RU", "/pv", "10.0.0", "/o")
Invoke-Tool $makepri @("new", "/pr", $layout, "/cf", $priConfig, "/mn", $manifestPath, "/of", (Join-Path $layout "resources.pri"), "/o")

# --- 6. makeappx -----------------------------------------------------------------------
Step "makeappx pack"
$makeappx = Find-SdkTool "makeappx.exe"
$msix = Join-Path $OutDir "CMP_$($Version)_x64.msix"
Invoke-Tool $makeappx @("pack", "/d", $layout, "/p", $msix, "/o")

# --- 7. Подпись для локальной проверки -------------------------------------------------
if ($Sign) {
    Step "Подпись самоподписанным сертификатом ($($id.Publisher))"
    $cert = Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.Subject -eq $id.Publisher -and $_.NotAfter -gt (Get-Date) } | Select-Object -First 1
    if (-not $cert) {
        $cert = New-SelfSignedCertificate -Type Custom -Subject $id.Publisher -KeyUsage DigitalSignature `
            -FriendlyName "CMP MSIX local test" -CertStoreLocation Cert:\CurrentUser\My `
            -TextExtension @("2.5.29.37={text}1.3.6.1.5.5.7.3.3", "2.5.29.19={text}")
    }
    $signtool = Find-SdkTool "signtool.exe"
    Invoke-Tool $signtool @("sign", "/fd", "SHA256", "/sha1", $cert.Thumbprint, "/s", "My", $msix)
    $cer = Join-Path $OutDir "CMP-local-test.cer"
    Export-Certificate -Cert $cert -FilePath $cer | Out-Null

    if ($Install) {
        $trusted = Get-ChildItem Cert:\LocalMachine\TrustedPeople | Where-Object { $_.Thumbprint -eq $cert.Thumbprint }
        if (-not $trusted) {
            Step "Добавляю сертификат в «Доверенные лица» компьютера (нужны права администратора)"
            $cerFull = (Resolve-Path $cer).Path
            Start-Process powershell -Verb RunAs -Wait -ArgumentList @(
                "-NoProfile", "-Command",
                "Import-Certificate -FilePath '$cerFull' -CertStoreLocation Cert:\LocalMachine\TrustedPeople | Out-Null")
        }
        Step "Установка пакета"
        Add-AppxPackage -Path (Resolve-Path $msix).Path -ForceApplicationShutdown
    }
}

Write-Host ""
Write-Host "Готово: $msix" -ForegroundColor Green
if (-not $Sign) { Write-Host "Этот файл загружается в Partner Center (Packages). Подписывать его не нужно." }
