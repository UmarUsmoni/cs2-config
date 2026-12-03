#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$CommitMessage = "chore: sync CS2 config from local cfg"
)

$ErrorActionPreference = "Stop"

function Get-CS2CfgDirectory {
    $regPaths = @(
        @{ Path = "HKCU:\Software\Valve\Steam"; Name = "SteamPath" },
        @{ Path = "HKLM:\SOFTWARE\WOW6432Node\Valve\Steam"; Name = "InstallPath" },
        @{ Path = "HKLM:\SOFTWARE\Valve\Steam"; Name = "InstallPath" }
    )
    $steamPath = $null
    foreach ($entry in $regPaths) {
        if (Test-Path $entry.Path) {
            $val = (Get-ItemProperty -Path $entry.Path -Name $entry.Name -ErrorAction SilentlyContinue).($entry.Name)
            if ($val) {
                $normalized = $val -replace "/", "\"
                if (Test-Path $normalized) {
                    $steamPath = $normalized
                    break
                }
            }
        }
    }
    if (-not $steamPath) { return $null }

    $libraries = [System.Collections.Generic.List[string]]::new()
    $libraries.Add($steamPath)
    $vdfPath = Join-Path $steamPath "steamapps\libraryfolders.vdf"
    if (Test-Path $vdfPath) {
        foreach ($line in (Get-Content -Path $vdfPath -Encoding UTF8)) {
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
        if (Test-Path $cfgDir) { return $cfgDir }
    }
    return $null
}

$repoDir = $PSScriptRoot
$cs2CfgDir = Get-CS2CfgDirectory
if (-not $cs2CfgDir) {
    Write-Host "[ОШИБКА] Не удалось найти папку CS2 cfg." -ForegroundColor Red
    exit 1
}

$cfgFiles = @("autoexec.cfg", "cs2_aliases.cfg", "cs2_secondbinds.cfg", "cs2_binds.cfg", "cs2_buybinds.cfg", "cs2_settings.cfg", "cs2_hud.cfg", "prac.cfg")

foreach ($file in $cfgFiles) {
    $src = Join-Path $cs2CfgDir $file
    $dst = Join-Path $repoDir $file
    if (Test-Path $src) {
        Copy-Item -Path $src -Destination $dst -Force
        Write-Host "[SYNC] Скопирован $file -> $dst" -ForegroundColor Green
    } else {
        Write-Host "[WARN] Файл не найден в CS2 cfg: $src" -ForegroundColor Yellow
    }
}

Push-Location $repoDir
try {
    git add $cfgFiles
    $changes = git status --porcelain $cfgFiles
    if (-not $changes) {
        Write-Host "[OK] Изменений нет, пуш не требуется." -ForegroundColor Cyan
        exit 0
    }
    git commit -m $CommitMessage
    git push
    Write-Host "[OK] Изменения отправлены в GitHub." -ForegroundColor Green
}
finally {
    Pop-Location
}
