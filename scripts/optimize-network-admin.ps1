<#
.SYNOPSIS
    Optimizes Windows 10 Ethernet NIC, DNS, Delivery Optimization, and CS2 UDP QoS for low-latency gaming.
.DESCRIPTION
    Reversible script (paired with restore-network-admin.ps1).
    - Saves pre-change snapshot to %ProgramData%\cs2-network-backup\backup.json (first run only).
    - Ensures NIC power saving / EEE / Green Ethernet / Interrupt Moderation / Flow Control / LSOv2 are disabled if supported.
    - Sets fastest measured DNS (8.8.8.8 primary, 1.1.1.1 secondary) to bypass router DNS proxy latency.
    - Caps Windows Delivery Optimization background/foreground bandwidth so updates do not spike CS2 ping/jitter.
    - Configures Multimedia SystemProfile (Games) priority and creates a DSCP 46 (EF) QoS policy for cs2.exe UDP traffic.
    - Intentionally omits placebo TCP tweaks (Nagle/TcpAckFrequency/etc.) since CS2 uses UDP via Steam Datagram Relay.
.NOTES
    Run in an elevated PowerShell (Administrator) session AFTER closing CS2 or when a brief NIC update is acceptable.
#>
[CmdletBinding()]
param(
    [string]$AdapterName = "Ethernet",
    [string[]]$DnsServers = @("8.8.8.8", "1.1.1.1"),
    [string]$BackupDir = (Join-Path $env:ProgramData "cs2-network-backup")
)

$ErrorActionPreference = "Stop"

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Set-RegistryValueSafe {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Value,
        [Parameter(Mandatory)][ValidateSet("DWord", "String")][string]$Type
    )
    if (-not (Test-Path $Path)) {
        New-Item -Path $Path -Force | Out-Null
    }
    if ($Type -eq "DWord") {
        # Convert signed/unsigned 32-bit values (e.g. 0xFFFFFFFF / 4294967295) cleanly for .NET Registry API
        $u32 = [uint32]([int64]$Value -band [int64]4294967295)
        $dwordVal = [BitConverter]::ToInt32([BitConverter]::GetBytes($u32), 0)
        $subKeyPath = $Path -replace '^HKLM:\\', ''
        [Microsoft.Win32.Registry]::SetValue("HKEY_LOCAL_MACHINE\$subKeyPath", $Name, $dwordVal, [Microsoft.Win32.RegistryValueKind]::DWord)
    } else {
        Set-ItemProperty -Path $Path -Name $Name -Value ([string]$Value) -Type String
    }
}

function Get-RegistryBackupEntry {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string[]]$Names
    )
    $entries = @{}
    foreach ($name in $Names) {
        $exists = $false
        $val = $null
        if (Test-Path $Path) {
            $item = Get-ItemProperty -Path $Path -Name $name -ErrorAction SilentlyContinue
            if ($null -ne $item -and $null -ne $item.PSObject.Properties[$name]) {
                $exists = $true
                $val = $item.$name
            }
        }
        $entries[$name] = @{
            Exists = $exists
            Value  = $val
        }
    }
    return $entries
}

if (-not (Test-IsAdmin)) {
    Write-Error "Administrator privileges required. Right-click PowerShell -> Run as Administrator, then re-run this script."
    exit 1
}

$nic = Get-NetAdapter -Name $AdapterName -ErrorAction Stop
Write-Host "[*] Target NIC: $($nic.Name) ($($nic.InterfaceDescription), LinkSpeed=$($nic.LinkSpeed))" -ForegroundColor Cyan

# Locate NIC class registry path for PnPCapabilities
$nicClassRegPath = $null
$classRoot = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}"
Get-ChildItem -Path $classRoot -ErrorAction SilentlyContinue | ForEach-Object {
    $p = Get-ItemProperty -Path $_.PSPath -ErrorAction SilentlyContinue
    if ($p -and $p.NetCfgInstanceId -eq $nic.InterfaceGuid) {
        $nicClassRegPath = $_.PSPath
    }
}

$tcpipIfPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($nic.InterfaceGuid)"
$doPolicyPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization"
$pschedPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Psched"
$mmPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile"
$gamesPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games"

# 1. Backup pre-optimization state (only if no backup exists yet)
if (-not (Test-Path $BackupDir)) {
    New-Item -Path $BackupDir -ItemType Directory -Force | Out-Null
}
$backupFile = Join-Path $BackupDir "backup.json"
if (-not (Test-Path $backupFile)) {
    Write-Host "[*] Saving pre-optimization backup to $backupFile ..." -ForegroundColor Yellow

    $tcpipProps = Get-ItemProperty -Path $tcpipIfPath -ErrorAction SilentlyContinue
    $staticNameServer = if ($tcpipProps -and $tcpipProps.PSObject.Properties["NameServer"]) { [string]$tcpipProps.NameServer } else { "" }
    $currentDns = (Get-DnsClientServerAddress -InterfaceAlias $AdapterName -AddressFamily IPv4).ServerAddresses

    $advProps = @(Get-NetAdapterAdvancedProperty -Name $AdapterName -ErrorAction SilentlyContinue | ForEach-Object {
        @{
            RegistryKeyword = $_.RegistryKeyword
            DisplayName     = $_.DisplayName
            RegistryValue   = @($_.RegistryValue)
        }
    })

    $pnpBackup = if ($nicClassRegPath) {
        Get-RegistryBackupEntry -Path $nicClassRegPath -Names @("PnPCapabilities")
    } else {
        @{}
    }

    $qosExisting = $null -ne (Get-NetQosPolicy -Name "CS2_LowLatency_UDP" -ErrorAction SilentlyContinue)

    $backup = [ordered]@{
        Timestamp      = (Get-Date).ToString("o")
        AdapterName    = $AdapterName
        InterfaceGuid  = [string]$nic.InterfaceGuid
        NicClassPath   = $nicClassRegPath
        DnsWasDhcp     = [string]::IsNullOrWhiteSpace($staticNameServer)
        DnsServers     = @($currentDns)
        AdvProperties  = $advProps
        PnPCapabilities = $pnpBackup
        QosPolicyExisted = $qosExisting
        Registry       = [ordered]@{
            DeliveryOptimization = Get-RegistryBackupEntry -Path $doPolicyPath -Names @(
                "DODownloadMode",
                "DOPercentageMaxBackgroundBandwidth",
                "DOPercentageMaxForegroundBandwidth"
            )
            Psched               = Get-RegistryBackupEntry -Path $pschedPath -Names @("NonBestEffortLimit")
            MultimediaProfile    = Get-RegistryBackupEntry -Path $mmPath -Names @("NetworkThrottlingIndex", "SystemResponsiveness")
            MultimediaGames      = Get-RegistryBackupEntry -Path $gamesPath -Names @("GPU Priority", "Priority", "Scheduling Category", "SFIO Priority")
        }
    }

    $backup | ConvertTo-Json -Depth 8 | Set-Content -Path $backupFile -Encoding UTF8
    Write-Host "[+] Backup saved." -ForegroundColor Green
} else {
    Write-Host "[*] Existing backup found at $backupFile (preserving original state)." -ForegroundColor DarkGray
}

# 2. NIC Advanced Properties (only apply if supported and different from target "0")
$disableKeywords = @(
    "*EEE",
    "EEE",
    "EnableGreenEthernet",
    "GreenEthernet",
    "*GreenEthernet",
    "PowerSavingMode",
    "*PowerSavingMode",
    "AdvancedEEE",
    "UltraLowPowerMode",
    "*InterruptModeration",
    "*FlowControl",
    "*LsoV2IPv4",
    "*LsoV2IPv6"
)

$existingAdv = Get-NetAdapterAdvancedProperty -Name $AdapterName -ErrorAction SilentlyContinue
$needsRestart = $false
foreach ($kw in $disableKeywords) {
    $prop = $existingAdv | Where-Object { $_.RegistryKeyword -eq $kw } | Select-Object -First 1
    if ($null -ne $prop) {
        $currentVal = ($prop.RegistryValue -join ",")
        if ($currentVal -ne "0") {
            Write-Host "[*] Setting NIC property $kw ($($prop.DisplayName)): $currentVal -> 0" -ForegroundColor Cyan
            Set-NetAdapterAdvancedProperty -Name $AdapterName -RegistryKeyword $kw -RegistryValue 0 -NoRestart
            $needsRestart = $true
        } else {
            Write-Host "[=] NIC property $kw ($($prop.DisplayName)) already 0." -ForegroundColor DarkGray
        }
    }
}

if ($nicClassRegPath) {
    $curPnp = (Get-ItemProperty -Path $nicClassRegPath -Name "PnPCapabilities" -ErrorAction SilentlyContinue).PnPCapabilities
    if ($curPnp -ne 24) {
        Write-Host "[*] Setting NIC PnPCapabilities -> 24 (disable OS power-off)" -ForegroundColor Cyan
        Set-RegistryValueSafe -Path $nicClassRegPath -Name "PnPCapabilities" -Value 24 -Type DWord
    } else {
        Write-Host "[=] NIC PnPCapabilities already 24 (OS power-off disabled)." -ForegroundColor DarkGray
    }
}

if ($needsRestart) {
    Write-Host "[*] Restarting adapter $AdapterName to apply NIC driver changes..." -ForegroundColor Yellow
    Restart-NetAdapter -Name $AdapterName
    Start-Sleep -Seconds 2
}

# 3. Set fastest measured IPv4 DNS
Write-Host "[*] Setting IPv4 DNS on '$AdapterName' to: $($DnsServers -join ', ')" -ForegroundColor Cyan
Set-DnsClientServerAddress -InterfaceAlias $AdapterName -ServerAddresses $DnsServers
Clear-DnsClientCache

# 4. Delivery Optimization & Psched (prevent background update bufferbloat)
Write-Host "[*] Configuring Windows Delivery Optimization & Psched limits..." -ForegroundColor Cyan
Set-RegistryValueSafe -Path $doPolicyPath -Name "DODownloadMode" -Value 0 -Type DWord
Set-RegistryValueSafe -Path $doPolicyPath -Name "DOPercentageMaxBackgroundBandwidth" -Value 10 -Type DWord
Set-RegistryValueSafe -Path $doPolicyPath -Name "DOPercentageMaxForegroundBandwidth" -Value 25 -Type DWord
Set-RegistryValueSafe -Path $pschedPath -Name "NonBestEffortLimit" -Value 0 -Type DWord

# 5. Multimedia SystemProfile (Games) & CS2 UDP DSCP 46 QoS Policy
Write-Host "[*] Configuring Multimedia SystemProfile & Games priority..." -ForegroundColor Cyan
Set-RegistryValueSafe -Path $mmPath -Name "NetworkThrottlingIndex" -Value 0xFFFFFFFF -Type DWord
Set-RegistryValueSafe -Path $mmPath -Name "SystemResponsiveness" -Value 0 -Type DWord
Set-RegistryValueSafe -Path $gamesPath -Name "GPU Priority" -Value 8 -Type DWord
Set-RegistryValueSafe -Path $gamesPath -Name "Priority" -Value 6 -Type DWord
Set-RegistryValueSafe -Path $gamesPath -Name "Scheduling Category" -Value "High" -Type String
Set-RegistryValueSafe -Path $gamesPath -Name "SFIO Priority" -Value "High" -Type String

Write-Host "[*] Applying NetQosPolicy 'CS2_LowLatency_UDP' (DSCP 46 EF for cs2.exe UDP)..." -ForegroundColor Cyan
Remove-NetQosPolicy -Name "CS2_LowLatency_UDP" -Confirm:$false -ErrorAction SilentlyContinue
New-NetQosPolicy -Name "CS2_LowLatency_UDP" `
    -AppPathNameMatchCondition "cs2.exe" `
    -IPProtocolMatchCondition UDP `
    -DSCPAction 46 `
    -NetworkProfile All | Out-Null

Write-Host "[+] Network optimization complete. Run restore-network-admin.ps1 at any time to revert." -ForegroundColor Green
