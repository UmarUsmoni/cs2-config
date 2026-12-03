#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Branch = "main"
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$RepoBaseUrl = "https://raw.githubusercontent.com/UmarUsmoni/cs2-config/$Branch"

function Get-SteamInstallPath {
    $regPaths = @(
        @{ Path = "HKCU:\Software\Valve\Steam"; Name = "SteamPath" },
        @{ Path = "HKLM:\SOFTWARE\WOW6432Node\Valve\Steam"; Name = "InstallPath" },
        @{ Path = "HKLM:\SOFTWARE\Valve\Steam"; Name = "InstallPath" }
    )
    foreach ($entry in $regPaths) {
        if (Test-Path $entry.Path) {
            $val = (Get-ItemProperty -Path $entry.Path -Name $entry.Name -ErrorAction SilentlyContinue).($entry.Name)
            if ($val) {
                $normalized = $val -replace "/", "\"
                if (Test-Path $normalized) {
                    return $normalized
                }
            }
        }
    }
    return $null
}

function Get-CS2CfgDirectory {
    $steamPath = Get-SteamInstallPath
    if (-not $steamPath) {
        return $null
    }

    $libraries = [System.Collections.Generic.List[string]]::new()
    $libraries.Add($steamPath)

    $vdfPath = Join-Path $steamPath "steamapps\libraryfolders.vdf"
    if (Test-Path $vdfPath) {
        $vdfLines = Get-Content -Path $vdfPath -Encoding UTF8
        foreach ($line in $vdfLines) {
            if ($line -match '"path"\s+"([^"]+)"') {
                $libPath = $Matches[1] -replace "\\\\", "\"
                if ($libPath -and -not $libraries.Contains($libPath)) {
                    $libraries.Add($libPath)
                }
            }
        }
    }

    foreach ($lib in $libraries) {
        $cfgDir = Join-Path $lib "steamapps\common\Counter-Strike Global Offensive\game\csgo\cfg"
        if (Test-Path $cfgDir) {
            return $cfgDir
        }
    }
    return $null
}

Write-Host "=== Установка CS2 конфига (UmarUsmoni/cs2-config) ===" -ForegroundColor Cyan

$cs2CfgDir = Get-CS2CfgDirectory
if (-not $cs2CfgDir) {
    Write-Host "[ОШИБКА] Не удалось автоматически найти папку cfg Counter-Strike 2." -ForegroundColor Red
    Write-Host "Проверьте, что Steam и CS2 установлены на этом ПК." -ForegroundColor Yellow
    exit 1
}

Write-Host "[OK] Найдена папка CS2 cfg: $cs2CfgDir" -ForegroundColor Green

$files = @("autoexec.cfg", "cs2_aliases.cfg", "cs2_secondbinds.cfg", "cs2_binds.cfg", "cs2_buybinds.cfg", "cs2_settings.cfg", "cs2_hud.cfg", "prac.cfg")
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

foreach ($file in $files) {
    $url = "$RepoBaseUrl/$file"
    $dest = Join-Path $cs2CfgDir $file

    if (Test-Path $dest) {
        $backup = "$dest.bak"
        Copy-Item -Path $dest -Destination $backup -Force
        Write-Host "[BACKUP] Создана резервная копия: $backup" -ForegroundColor DarkGray
    }

    Write-Host "[DOWNLOAD] Загрузка $file ..." -ForegroundColor Gray
    $response = Invoke-WebRequest -Uri $url -UseBasicParsing
    [System.IO.File]::WriteAllText($dest, $response.Content, $utf8NoBom)
    Write-Host "[OK] Установлен файл: $dest" -ForegroundColor Green
}

Write-Host ""
Write-Host "Готово! Персональные настройки видео и local.cfg не изменялись." -ForegroundColor Cyan
Write-Host "Напоминание: добавьте в параметры запуска CS2 в Steam:" -ForegroundColor Yellow
Write-Host "  +exec autoexec.cfg" -ForegroundColor White
Write-Host "При необходимости создайте local.cfg в папке cfg для локального fps_max / gamma." -ForegroundColor Gray
