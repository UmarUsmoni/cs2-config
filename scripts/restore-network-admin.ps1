<#
.SYNOPSIS
    Reverts all network changes applied by optimize-network-admin.ps1.
.DESCRIPTION
    Reads %ProgramData%\cs2-network-backup\backup.json and restores:
    - Original IPv4 DNS configuration (DHCP or static servers)
    - Original NIC advanced properties and PnPCapabilities
    - Original Windows Delivery Optimization, Psched, and Multimedia SystemProfile registry keys
    - Removes the CS2_LowLatency_UDP QoS policy (if it did not exist prior to optimization)
.NOTES
    Run in an elevated PowerShell (Administrator) session.
#>
[CmdletBinding()]
param(
    [string]$AdapterName = "Ethernet",
    [string]$BackupDir = (Join-Path $env:ProgramData "cs2-network-backup")
)

$ErrorActionPreference = "Stop"

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Restore-RegistryGroup {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$BackupGroup,
        [Parameter(Mandatory)][hashtable]$Types
    )
    if ($null -eq $BackupGroup) { return }
    foreach ($prop in $BackupGroup.PSObject.Properties) {
        $name = $prop.Name
        $entry = $prop.Value
        if ($entry.Exists) {
            if (-not (Test-Path $Path)) {
                New-Item -Path $Path -Force | Out-Null
            }
            $type = $Types[$name]
            if ($type -eq "DWord") {
                $valUint = [uint32]([int64]$entry.Value -band [int64]4294967295)
                $dwordVal = [BitConverter]::ToInt32([BitConverter]::GetBytes($valUint), 0)
                $subKeyPath = $Path -replace '^HKLM:\\', ''
                [Microsoft.Win32.Registry]::SetValue("HKEY_LOCAL_MACHINE\$subKeyPath", $name, $dwordVal, [Microsoft.Win32.RegistryValueKind]::DWord)
            } else {
                Set-ItemProperty -Path $Path -Name $name -Value ([string]$entry.Value) -Type String
            }
        } else {
            if (Test-Path $Path) {
                Remove-ItemProperty -Path $Path -Name $name -ErrorAction SilentlyContinue
            }
        }
    }
}

if (-not (Test-IsAdmin)) {
    Write-Error "Administrator privileges required. Right-click PowerShell -> Run as Administrator, then re-run this script."
    exit 1
}

$backupFile = Join-Path $BackupDir "backup.json"
if (-not (Test-Path $backupFile)) {
    Write-Warning "Backup file not found at $backupFile. Performing fallback cleanup of CS2 QoS and DO bandwidth caps..."
    Remove-NetQosPolicy -Name "CS2_LowLatency_UDP" -Confirm:$false -ErrorAction SilentlyContinue
    $doPolicyPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization"
    if (Test-Path $doPolicyPath) {
        Remove-ItemProperty -Path $doPolicyPath -Name "DOPercentageMaxBackgroundBandwidth" -ErrorAction SilentlyContinue
        Remove-ItemProperty -Path $doPolicyPath -Name "DOPercentageMaxForegroundBandwidth" -ErrorAction SilentlyContinue
    }
    Set-DnsClientServerAddress -InterfaceAlias $AdapterName -ResetServerAddresses
    Clear-DnsClientCache
    Write-Host "[+] Fallback restore complete (DNS reset to DHCP)." -ForegroundColor Green
    exit 0
}

$backup = Get-Content -Path $backupFile -Raw -Encoding UTF8 | ConvertFrom-Json
$targetAdapter = if ($backup.AdapterName) { $backup.AdapterName } else { $AdapterName }

Write-Host "[*] Restoring network settings for '$targetAdapter' from $backupFile ..." -ForegroundColor Cyan

# 1. Restore DNS
if ($backup.DnsWasDhcp) {
    Write-Host "[*] Resetting IPv4 DNS to DHCP..." -ForegroundColor Cyan
    Set-DnsClientServerAddress -InterfaceAlias $targetAdapter -ResetServerAddresses
} elseif ($backup.DnsServers -and $backup.DnsServers.Count -gt 0) {
    Write-Host "[*] Restoring IPv4 DNS to: $($backup.DnsServers -join ', ')" -ForegroundColor Cyan
    Set-DnsClientServerAddress -InterfaceAlias $targetAdapter -ServerAddresses @($backup.DnsServers)
}
Clear-DnsClientCache

# 2. Restore NIC Advanced Properties (only those that changed)
$currentAdv = Get-NetAdapterAdvancedProperty -Name $targetAdapter -ErrorAction SilentlyContinue
$needsRestart = $false
foreach ($saved in $backup.AdvProperties) {
    $cur = $currentAdv | Where-Object { $_.RegistryKeyword -eq $saved.RegistryKeyword } | Select-Object -First 1
    if ($null -ne $cur -and $null -ne $saved.RegistryValue -and $saved.RegistryValue.Count -gt 0) {
        $savedJoined = ($saved.RegistryValue -join ",")
        $curJoined = ($cur.RegistryValue -join ",")
        if ($curJoined -ne $savedJoined) {
            Write-Host "[*] Restoring NIC property $($saved.RegistryKeyword): $curJoined -> $savedJoined" -ForegroundColor Cyan
            if ($saved.RegistryValue.Count -eq 1) {
                Set-NetAdapterAdvancedProperty -Name $targetAdapter -RegistryKeyword $saved.RegistryKeyword -RegistryValue $saved.RegistryValue[0] -NoRestart
            } else {
                Set-NetAdapterAdvancedProperty -Name $targetAdapter -RegistryKeyword $saved.RegistryKeyword -RegistryValue @($saved.RegistryValue) -NoRestart
            }
            $needsRestart = $true
        }
    }
}

# Restore PnPCapabilities
if ($backup.NicClassPath -and $backup.PnPCapabilities) {
    Restore-RegistryGroup -Path $backup.NicClassPath -BackupGroup $backup.PnPCapabilities -Types @{
        "PnPCapabilities" = "DWord"
    }
}

if ($needsRestart) {
    Write-Host "[*] Restarting adapter $targetAdapter to apply restored NIC properties..." -ForegroundColor Yellow
    Restart-NetAdapter -Name $targetAdapter
    Start-Sleep -Seconds 2
}

# 3. Restore Registry Settings
$doPolicyPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization"
$pschedPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Psched"
$mmPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile"
$gamesPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games"

Restore-RegistryGroup -Path $doPolicyPath -BackupGroup $backup.Registry.DeliveryOptimization -Types @{
    "DODownloadMode"                     = "DWord"
    "DOPercentageMaxBackgroundBandwidth" = "DWord"
    "DOPercentageMaxForegroundBandwidth" = "DWord"
}

Restore-RegistryGroup -Path $pschedPath -BackupGroup $backup.Registry.Psched -Types @{
    "NonBestEffortLimit" = "DWord"
}

Restore-RegistryGroup -Path $mmPath -BackupGroup $backup.Registry.MultimediaProfile -Types @{
    "NetworkThrottlingIndex" = "DWord"
    "SystemResponsiveness"   = "DWord"
}

Restore-RegistryGroup -Path $gamesPath -BackupGroup $backup.Registry.MultimediaGames -Types @{
    "GPU Priority"        = "DWord"
    "Priority"            = "DWord"
    "Scheduling Category" = "String"
    "SFIO Priority"       = "String"
}

# 4. Remove QoS policy if it did not exist originally
if (-not $backup.QosPolicyExisted) {
    Write-Host "[*] Removing NetQosPolicy 'CS2_LowLatency_UDP'..." -ForegroundColor Cyan
    Remove-NetQosPolicy -Name "CS2_LowLatency_UDP" -Confirm:$false -ErrorAction SilentlyContinue
}

Write-Host "[+] Network settings successfully restored to pre-optimization state." -ForegroundColor Green
